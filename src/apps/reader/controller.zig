//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Top-level E-Reader application controller coordinating the book shelf,
//! document reader state machine, annotations, offline Ethos-U55 translation
//! overlay, OPDS/LAN/KOSync/USB-MSC sync, and reader settings.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const layout_mod = @import("layout.zig");
const settings_mod = @import("settings.zig");
const library_mod = @import("library.zig");
const reader_mod = @import("reader.zig");
const annotations_mod = @import("annotations.zig");
const translate_mod = @import("translate_overlay.zig");
const sync_mod = @import("sync.zig");
const cbz_pages_mod = @import("cbz_pages.zig");
const position_sync_mod = @import("position_sync.zig");
const settings_input_mod = @import("settings_input.zig");
const search_mod = @import("search.zig");

pub const ReaderSettings = settings_mod.ReaderSettings;
pub const LibraryShelf = library_mod.LibraryShelf;
pub const BookFormat = library_mod.BookFormat;
pub const ReaderEngine = reader_mod.ReaderEngine;
pub const DocumentFormat = reader_mod.DocumentFormat;
pub const RefreshHint = reader_mod.RefreshHint;
pub const HardwareButton = reader_mod.HardwareButton;
pub const SwipeDirection = reader_mod.SwipeDirection;
pub const ReaderAction = reader_mod.ReaderAction;
pub const SavedPosition = reader_mod.SavedPosition;
pub const AnnotationManager = annotations_mod.AnnotationManager;
pub const HighlightColor = annotations_mod.HighlightColor;
pub const TranslateOverlay = translate_mod.TranslateOverlay;
pub const OverlayStatus = translate_mod.OverlayStatus;
pub const SyncManager = sync_mod.SyncManager;
pub const ProgressSnapshot = sync_mod.ProgressSnapshot;
pub const SyncAction = sync_mod.SyncAction;
pub const UserConflictChoice = sync_mod.UserConflictChoice;

pub const max_saved_positions: usize = library_mod.max_books;
pub const max_page_text_lines: usize = 42;
pub const max_page_line_bytes: usize = 128;

pub const PageTextLine = struct {
    buf: [max_page_line_bytes]u8 = @splat(0),
    len: u8 = 0,
    is_paragraph_end: bool = false,
    is_heading: bool = false,
    is_indented: bool = false,

    pub fn text(self: *const PageTextLine) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Screen = enum(u8) {
    library = 0,
    reading = 1,
    toc = 2,
    annotations = 3,
    sync = 4,
    settings = 5,
    kosync_conflict = 6,
    search = 7,
};

pub const KeyboardTarget = enum(u8) {
    none = 0,
    library_search = 1,
    dict_note = 2,
    in_book_search = 3,
};

pub const BookAction = enum(u8) {
    open = 0,
    bookmark = 1,
    info = 2,
    delete = 3,

    pub fn label(self: BookAction) []const u8 {
        return switch (self) {
            .open => "Open",
            .bookmark => "Bookmark",
            .info => "Info",
            .delete => "Delete",
        };
    }
};

pub const BookActionSheetState = struct {
    visible: bool = false,
    book_id: u32 = 0,
    showing_info: bool = false,
    confirming_delete: bool = false,
};

pub const ControllerError = error{
    BookNotFound,
    NoBookOpen,
    LibraryLockedByUsb,
    NoPendingConflict,
};

pub const ReaderController = struct {
    screen: Screen = .library,
    settings: ReaderSettings = ReaderSettings.defaults(),
    shelf: LibraryShelf = LibraryShelf.init(),
    engine: ReaderEngine = ReaderEngine.init(),
    annotations: AnnotationManager = AnnotationManager.init(),
    translate: TranslateOverlay = TranslateOverlay.init(null),
    sync: SyncManager = SyncManager.init(),

    saved_positions: [max_saved_positions]SavedPosition = @splat(.{}),
    saved_position_count: usize = 0,

    page_lines: [max_page_text_lines]PageTextLine = @splat(.{}),
    page_line_count: usize = 0,
    chapter_heading_buf: [80]u8 = @splat(0),
    chapter_heading_len: u8 = 0,
    status_notice_buf: [64]u8 = @splat(0),
    status_notice_len: u8 = 0,

    needs_redraw: bool = true,
    pending_refresh: RefreshHint = .gc16_full,
    frontlight_dirty: bool = true,
    cadence_dirty: bool = true,
    settings_dirty: bool = false,
    reflow_dirty: bool = false,
    settings_tab: layout_mod.SettingsTab = .typography,
    book_sheet: BookActionSheetState = .{},
    est_minutes_left: ?u32 = null,
    battery_pct: ?u8 = null,
    home_requested: bool = false,
    now_ts: u64 = 0,
    /// Fixed-layout (CBZ/manga) page image drawer, bound per-frame by `ReaderApp`.
    image_page: ?cbz_pages_mod.ImagePageHook = null,
    /// Shared VirtualKeyboard state and active input target.
    kb: ui_gfx.keyboard.KeyboardState = .{},
    kb_target: KeyboardTarget = .none,
    search_query_buf: [ui_gfx.keyboard.max_capacity]u8 = @splat(0),
    search_query_len: u8 = 0,
    in_book_query_buf: [search_mod.max_query_len]u8 = @splat(0),
    in_book_query_len: u8 = 0,
    book_search: ?*const search_mod.InBookSearch = null,
    toc_page: usize = 0,
    annotations_page: usize = 0,
    search_page: usize = 0,
    last_reader_action: ReaderAction = .none,
    kosync_sync_requested: bool = false,
    opds_refresh_requested: bool = false,
    library_rescan_requested: bool = false,
    search_query_dirty: bool = false,
    search_jump_hit: ?usize = null,
    dict_note_submitted: bool = false,
    dict_note_cancelled: bool = false,

    pub fn init() ReaderController {
        return .{};
    }

    pub fn isKeyboardOpen(self: *const ReaderController) bool {
        return self.kb_target != .none;
    }

    pub fn openKeyboard(
        self: *ReaderController,
        target: KeyboardTarget,
        initial: []const u8,
        max_len: usize,
        placeholder: []const u8,
    ) void {
        self.kb.reset(initial, max_len, placeholder, false);
        self.kb.setBounds(ui_gfx.keyboard.KeyboardState.defaultBoundsFor(
            @max(self.engine.viewport_w, 1),
            @max(self.engine.viewport_h, 1),
        ));
        self.kb_target = target;
        self.markDirty(.du_fast);
    }

    pub fn closeKeyboard(self: *ReaderController) void {
        self.kb_target = .none;
        self.kb.clearActiveKey();
    }

    pub fn searchQuery(self: *const ReaderController) []const u8 {
        return self.search_query_buf[0..self.search_query_len];
    }

    pub fn setSearchQuery(self: *ReaderController, q: []const u8) void {
        const n = ui_gfx.utf8SafeLen(q[0..@min(q.len, self.search_query_buf.len)]);
        if (n > 0) @memcpy(self.search_query_buf[0..n], q[0..n]);
        self.search_query_len = @intCast(n);
        self.shelf.page_index = 0;
    }

    pub fn clearSearchQuery(self: *ReaderController) void {
        self.search_query_len = 0;
        self.shelf.page_index = 0;
    }

    pub fn inBookQuery(self: *const ReaderController) []const u8 {
        return self.in_book_query_buf[0..self.in_book_query_len];
    }

    pub fn setInBookQuery(self: *ReaderController, q: []const u8) void {
        const n = ui_gfx.utf8SafeLen(q[0..@min(q.len, self.in_book_query_buf.len)]);
        if (n > 0) @memcpy(self.in_book_query_buf[0..n], q[0..n]);
        self.in_book_query_len = @intCast(n);
        self.search_page = 0;
    }

    pub fn showZoomControls(self: *const ReaderController) bool {
        return self.engine.book_open and (self.engine.zoom.isZoomed() or (self.engine.hud_visible and self.engine.mode != .paged_reflow));
    }

    pub fn libraryTotalPages(self: *const ReaderController) usize {
        const lo = layout_mod.LibraryLayout.computeForShelf(
            @max(self.engine.viewport_w, 1),
            @max(self.engine.viewport_h, 1),
            self.shelf.shouldShowFilterBar(),
        );
        var idxs: [library_mod.max_books]usize = undefined;
        const visible = self.shelf.queryShelf(self.searchQuery(), &idxs);
        const per_page: usize = @max(lo.shelfMetrics(&self.shelf).items_per_page, 1);
        return @max((visible + per_page - 1) / per_page, 1);
    }

    pub fn nextLibraryPage(self: *ReaderController) bool {
        const total_pages = self.libraryTotalPages();
        if (self.shelf.page_index + 1 < total_pages) {
            self.shelf.page_index += 1;
            self.markDirty(.du_fast);
            return true;
        }
        return false;
    }

    pub fn prevLibraryPage(self: *ReaderController) bool {
        if (self.shelf.page_index > 0) {
            self.shelf.page_index -= 1;
            self.markDirty(.du_fast);
            return true;
        }
        return false;
    }

    pub fn cancelKosyncConflict(self: *ReaderController) void {
        self.sync.kosync.pending_conflict.active = false;
        self.screen = if (self.engine.book_open) .reading else .library;
        self.markDirty(.gc16_full);
    }

    pub fn setClockSec(self: *ReaderController, ts_sec: u64) void {
        self.now_ts = ts_sec;
    }

    pub fn setBatteryPct(self: *ReaderController, pct: ?u8) void {
        self.battery_pct = if (pct) |v| @min(v, 100) else null;
    }

    pub fn setViewport(self: *ReaderController, width: u16, height: u16) void {
        self.engine.viewport_w = @max(width, 1);
        self.engine.viewport_h = @max(height, 1);
    }

    pub fn clearPageText(self: *ReaderController) void {
        self.page_line_count = 0;
        self.chapter_heading_len = 0;
    }

    pub fn setChapterHeading(self: *ReaderController, title: []const u8) void {
        const n = ui_gfx.utf8SafeLen(title[0..@min(title.len, self.chapter_heading_buf.len)]);
        @memcpy(self.chapter_heading_buf[0..n], title[0..n]);
        self.chapter_heading_len = @intCast(n);
    }

    pub fn chapterHeading(self: *const ReaderController) []const u8 {
        return self.chapter_heading_buf[0..self.chapter_heading_len];
    }

    pub fn setStatusNotice(self: *ReaderController, msg: []const u8) void {
        const n = ui_gfx.utf8SafeLen(msg[0..@min(msg.len, self.status_notice_buf.len)]);
        @memcpy(self.status_notice_buf[0..n], msg[0..n]);
        self.status_notice_len = @intCast(n);
    }

    pub fn clearStatusNotice(self: *ReaderController) void {
        self.status_notice_len = 0;
    }

    pub fn statusNotice(self: *const ReaderController) []const u8 {
        return self.status_notice_buf[0..self.status_notice_len];
    }

    pub fn appendPageTextLine(self: *ReaderController, line: []const u8, is_paragraph_end: bool, is_heading: bool) void {
        self.appendPageTextLineIndented(line, is_paragraph_end, is_heading, false);
    }

    pub fn appendPageTextLineIndented(
        self: *ReaderController,
        line: []const u8,
        is_paragraph_end: bool,
        is_heading: bool,
        is_indented: bool,
    ) void {
        if (self.page_line_count >= max_page_text_lines) return;
        var slot = PageTextLine{
            .is_paragraph_end = is_paragraph_end,
            .is_heading = is_heading,
            .is_indented = is_indented,
        };
        const n = ui_gfx.utf8SafeLen(line[0..@min(line.len, max_page_line_bytes)]);
        @memcpy(slot.buf[0..n], line[0..n]);
        slot.len = @intCast(n);
        self.page_lines[self.page_line_count] = slot;
        self.page_line_count += 1;
    }

    pub fn navigate(self: *ReaderController, next_screen: Screen) void {
        if (self.screen != next_screen) {
            self.clearStatusNotice();
            self.screen = next_screen;
            self.markDirty(.gc16_full);
        }
    }

    pub fn openBookById(self: *ReaderController, book_id: u32) ControllerError!void {
        if (self.sync.usb_msc.isLibraryWriteLocked()) return error.LibraryLockedByUsb;
        const book = self.shelf.findBook(book_id) orelse return error.BookNotFound;

        self.clearStatusNotice();
        const prev_pos = self.findSavedPosition(book_id);
        self.engine.openBook(.{
            .book_id = book.id,
            .format = mapBookFormat(book.format),
            .total_pages = book.total_pages,
            .rtl_override = book.rtl_override,
            .resume_pos = prev_pos,
        }, self.settings);

        self.screen = .reading;
        _ = self.translate.onPageChanged(book.id, self.engine.current_page);
        self.markDirty(.gc16_full);
    }

    pub fn closeCurrentBook(self: *ReaderController) void {
        if (self.engine.closeBook(self.now_ts)) |pos| {
            self.persistPosition(pos);
        }
        self.clearStatusNotice();
        self.translate.onSuspend();
        self.screen = .library;
        self.markDirty(.gc16_full);
    }

    pub fn handleTap(self: *ReaderController, x: u16, y: u16) bool {
        self.last_reader_action = .none;
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);

        // Route touches to active VirtualKeyboard first.
        if (self.isKeyboardOpen()) {
            const kb_bounds = ui_gfx.keyboard.KeyboardState.defaultBoundsFor(w, h);
            if (kb_bounds.contains(x, y)) {
                return self.handleKeyboardTouch(kb_bounds, x, y);
            }
            if (self.kb_target == .library_search and self.screen == .library) {
                const lo = layout_mod.LibraryLayout.computeForShelf(w, h, self.shelf.shouldShowFilterBar());
                if (self.searchQuery().len > 0 and !lo.search_clear_btn.isEmpty() and lo.search_clear_btn.contains(x, y)) {
                    self.clearSearchQuery();
                    self.closeKeyboard();
                    self.markDirty(.gc16_full);
                    return true;
                }
                self.closeKeyboard();
                self.markDirty(.gc16_full);
                return true;
            }
            if (self.kb_target == .dict_note) {
                return true;
            }
            // For `.in_book_search`, allow tapping results / back / prev / next above keyboard.
        }

        switch (self.screen) {
            .reading => {
                const lo = layout_mod.ReadingLayout.computeForSettings(w, h, self.settings, self.engine.rtl_active);
                if (!self.engine.book_open) {
                    if (lo.empty_back_pill.contains(x, y) or lo.empty_open_lib_pill.contains(x, y)) {
                        self.navigate(.library);
                        return true;
                    }
                    return false;
                }
                // Floating Zoom [-] / 100% / [+] control bar hit-tested strictly via ReadingLayout.
                if (self.showZoomControls() and !lo.zoom_bar.isEmpty() and lo.zoom_bar.contains(x, y)) {
                    if (lo.zoom_out_pill.contains(x, y)) {
                        const act = self.engine.handleHardwareButton(.zoom_out, self.settings);
                        self.afterReaderAction(act);
                        return true;
                    }
                    if (lo.zoom_reset_pill.contains(x, y)) {
                        self.engine.zoom.reset();
                        self.engine.last_refresh_hint = .gc16_full;
                        self.afterReaderAction(.zoom_changed);
                        return true;
                    }
                    if (lo.zoom_in_pill.contains(x, y)) {
                        const act = self.engine.handleHardwareButton(.zoom_in, self.settings);
                        self.afterReaderAction(act);
                        return true;
                    }
                    return true;
                }
                // Top 7-slot HUD toolbar hit-tested strictly via ReadingLayout.hud_slots.
                if (self.engine.hud_visible) {
                    if (lo.hud_bar.contains(x, y)) {
                        for (lo.hud_slots, 0..) |slot_r, slot| {
                            if (!slot_r.contains(x, y)) continue;
                            switch (slot) {
                                0 => self.closeCurrentBook(),
                                1 => {
                                    self.engine.hud_visible = false;
                                    self.toc_page = 0;
                                    self.navigate(.toc);
                                },
                                2 => {
                                    self.engine.hud_visible = false;
                                    self.search_page = 0;
                                    self.navigate(.search);
                                    self.openKeyboard(.in_book_search, self.inBookQuery(), search_mod.max_query_len, "Search in book...");
                                },
                                3 => {
                                    self.engine.hud_visible = false;
                                    self.annotations_page = 0;
                                    self.navigate(.annotations);
                                },
                                4 => {
                                    _ = self.toggleTranslateOverlay();
                                },
                                5 => {
                                    self.engine.hud_visible = false;
                                    self.navigate(.sync);
                                },
                                else => {
                                    self.engine.hud_visible = false;
                                    self.navigate(.settings);
                                },
                            }
                            return true;
                        }
                        return true;
                    }
                } else if (self.engine.book_open and !lo.dogear_zone.isEmpty() and lo.dogear_zone.contains(x, y)) {
                    _ = self.toggleCurrentPageBookmark("Dog-Ear Bookmark") catch return false;
                    return true;
                }
                if (self.engine.book_open and !lo.footer_hit.isEmpty() and lo.footer_hit.contains(x, y)) {
                    _ = self.settings.cycleFooterInfoMode();
                    self.settings_dirty = true;
                    self.markDirty(.du_fast);
                    return true;
                }
                if (self.translate.tapBubbleAt(x, y) != null) {
                    self.markDirty(.du_fast);
                    return true;
                }
                const action = self.engine.handleTap(x, y, self.settings);
                self.afterReaderAction(action);
                return action != .none;
            },
            .library => return self.handleLibraryTap(x, y),
            .toc => return self.handleTocTap(w, h, x, y),
            .settings => return self.handleSettingsTap(x, y),
            .annotations => return self.handleAnnotationsTap(w, h, x, y),
            .sync => return self.handleSyncTap(w, h, x, y),
            .search => return self.handleSearchTap(w, h, x, y),
            .kosync_conflict => {
                const lo = layout_mod.ConflictLayout.compute(w, h);
                if (lo.cancel_pill.contains(x, y)) {
                    self.cancelKosyncConflict();
                    return true;
                }
                const choice: UserConflictChoice = if (lo.keep_local_pill.contains(x, y))
                    .keep_local
                else if (lo.use_remote_pill.contains(x, y))
                    .use_remote
                else
                    return false;
                _ = self.resolveKosyncConflict(choice) catch return false;
                return true;
            },
        }
    }

    pub fn handleDoubleTap(self: *ReaderController, x: u16, y: u16) bool {
        if (self.screen != .reading or self.isKeyboardOpen()) return false;
        const action = self.engine.handleDoubleTap(x, y);
        self.afterReaderAction(action);
        return action != .none;
    }

    pub fn handleSwipe(self: *ReaderController, dir: SwipeDirection) bool {
        self.last_reader_action = .none;
        if (self.isKeyboardOpen()) return true;
        return switch (self.screen) {
            .reading => blk: {
                const action = self.engine.handleSwipe(dir, self.settings);
                self.afterReaderAction(action);
                break :blk action != .none;
            },
            .library => blk: {
                if (self.book_sheet.visible) break :blk true;
                break :blk switch (dir) {
                    .left => self.nextLibraryPage(),
                    .right => self.prevLibraryPage(),
                    else => false,
                };
            },
            .toc => switch (dir) {
                .left, .up => self.stepTocPage(1),
                .right, .down => self.stepTocPage(-1),
            },
            .annotations => switch (dir) {
                .left, .up => self.stepAnnotationsPage(1),
                .right, .down => self.stepAnnotationsPage(-1),
            },
            .search => switch (dir) {
                .left, .up => self.stepSearchPage(1),
                .right, .down => self.stepSearchPage(-1),
            },
            else => false,
        };
    }

    pub fn handlePinch(self: *ReaderController, scale_permille: u16) bool {
        if (self.screen != .reading or !self.engine.book_open or self.isKeyboardOpen()) return false;
        const target_pct: u16 = @intCast(std.math.clamp(
            (@as(u32, self.engine.zoom.scale_pct) * @as(u32, @max(scale_permille, 100))) / 1000,
            reader_mod.min_zoom_pct,
            reader_mod.max_zoom_pct,
        ));
        self.engine.zoom.setScale(target_pct, self.engine.viewport_w, self.engine.viewport_h);
        self.markDirty(.du_fast);
        return true;
    }

    pub fn handleButton(self: *ReaderController, btn: HardwareButton) bool {
        if (self.isKeyboardOpen()) {
            if (btn == .back) {
                if (self.kb_target == .dict_note) self.dict_note_cancelled = true;
                self.closeKeyboard();
                self.markDirty(.gc16_full);
                return true;
            }
            return true;
        }
        switch (self.screen) {
            .reading => {
                const action = self.engine.handleHardwareButton(btn, self.settings);
                if (action == .translate_toggled) {
                    _ = self.translate.toggle(self.engine.book_id, self.engine.current_page);
                    self.markDirty(.du_fast);
                    return true;
                }
                if (action == .exit_to_library) {
                    self.closeCurrentBook();
                    return true;
                }
                self.afterReaderAction(action);
                return action != .none;
            },
            .toc => {
                if (btn == .back) {
                    self.screen = if (self.engine.book_open) .reading else .library;
                    self.markDirty(.gc16_full);
                    return true;
                }
                if (btn == .page_next) return self.stepTocPage(1);
                if (btn == .page_prev) return self.stepTocPage(-1);
                return false;
            },
            .annotations => {
                if (btn == .back) {
                    self.screen = if (self.engine.book_open) .reading else .library;
                    self.markDirty(.gc16_full);
                    return true;
                }
                if (btn == .page_next) return self.stepAnnotationsPage(1);
                if (btn == .page_prev) return self.stepAnnotationsPage(-1);
                return false;
            },
            .search => {
                if (btn == .back) {
                    self.closeKeyboard();
                    self.screen = if (self.engine.book_open) .reading else .library;
                    self.markDirty(.gc16_full);
                    return true;
                }
                if (btn == .page_next) return self.stepSearchPage(1);
                if (btn == .page_prev) return self.stepSearchPage(-1);
                return false;
            },
            .sync, .settings => {
                if (btn == .back) {
                    self.screen = if (self.engine.book_open) .reading else .library;
                    self.markDirty(.gc16_full);
                    return true;
                }
                return false;
            },
            .kosync_conflict => {
                if (btn == .back) {
                    self.cancelKosyncConflict();
                    return true;
                }
                return false;
            },
            .library => {
                if (btn == .back and self.book_sheet.visible) {
                    if (self.book_sheet.confirming_delete) {
                        self.book_sheet.confirming_delete = false;
                        self.markDirty(.du_fast);
                        return true;
                    }
                    self.closeBookActionSheet();
                    return true;
                }
                if (btn == .page_next) return self.nextLibraryPage();
                if (btn == .page_prev) return self.prevLibraryPage();
                return false;
            },
        }
    }

    pub fn toggleCurrentPageBookmark(self: *ReaderController, label_text: []const u8) ControllerError!bool {
        if (!self.engine.book_open) return error.NoBookOpen;
        const added = self.annotations.toggleBookmark(
            self.engine.book_id,
            self.engine.current_chapter,
            self.engine.current_page,
            label_text,
            self.now_ts,
        ) catch return error.NoBookOpen;
        self.markDirty(.du_fast);
        return added;
    }

    pub fn toggleTranslateOverlay(self: *ReaderController) OverlayStatus {
        const st = self.translate.toggle(self.engine.book_id, self.engine.current_page);
        self.markDirty(.du_fast);
        return st;
    }

    /// Reconciles remote KOSync position against local state; opens conflict modal if needed.
    pub fn applyRemoteKosync(self: *ReaderController, remote: ProgressSnapshot) SyncAction {
        return position_sync_mod.applyRemoteKosync(self, remote);
    }

    pub fn resolveKosyncConflict(self: *ReaderController, choice: UserConflictChoice) ControllerError!SyncAction {
        return position_sync_mod.resolveKosyncConflict(self, choice);
    }

    pub fn updateFrontlightPreset(self: *ReaderController, preset: settings_mod.FrontlightPreset) void {
        self.settings.frontlight.applyPreset(preset);
        self.frontlight_dirty = true;
        self.settings_dirty = true;
        self.markDirty(.du_fast);
    }

    pub fn updateGc16Cadence(self: *ReaderController, cadence: u8) void {
        self.settings.setGc16Cadence(cadence);
        self.cadence_dirty = true;
        self.settings_dirty = true;
    }

    /// Periodic tick for polling offline Ethos-U55 translation and USB-MSC rescans.
    pub fn onTick(self: *ReaderController, dt_ms: u32) void {
        _ = dt_ms;
        const prev_ov = self.translate.status;
        if (prev_ov == .detecting_bubbles or prev_ov == .translating) {
            const next_ov = self.translate.poll();
            if (next_ov != prev_ov) {
                self.markDirty(if (next_ov == .ready) .gc16_full else .du_fast);
            }
        }
        if (self.sync.usb_msc.state == .unmounted_needs_rescan) {
            if (self.sync.usb_msc.runPendingRescan() catch false) {
                self.markDirty(.gc16_full);
            }
        }
    }

    pub fn onSuspend(self: *ReaderController) void {
        if (self.engine.book_open and self.engine.progress_dirty) {
            const pos = self.engine.capturePosition(self.now_ts);
            self.persistPosition(pos);
            self.engine.markProgressSaved();
        }
        self.translate.onSuspend();
        self.sync.onSuspend();
    }

    pub fn onResume(self: *ReaderController) void {
        self.frontlight_dirty = true;
        self.cadence_dirty = true;
        if (self.screen == .reading and self.engine.book_open and self.translate.enabled and self.translate.status == .idle) {
            _ = self.translate.requestPage(self.engine.book_id, self.engine.current_page);
        }
        self.markDirty(.gc16_full);
    }

    pub fn takePendingRefresh(self: *ReaderController) RefreshHint {
        if (!self.needs_redraw) return .none;
        const hint = self.pending_refresh;
        self.needs_redraw = false;
        self.pending_refresh = .none;
        return hint;
    }

    pub fn findSavedPosition(self: *const ReaderController, book_id: u32) ?SavedPosition {
        return position_sync_mod.findSavedPosition(&self.saved_positions, self.saved_position_count, book_id);
    }

    pub fn recordSavedPosition(self: *ReaderController, pos: SavedPosition) void {
        self.persistPosition(pos);
    }

    pub fn hitTestLibraryBook(self: *const ReaderController, x: u16, y: u16) ?u32 {
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
        const lo = layout_mod.LibraryLayout.computeForShelf(w, h, self.shelf.shouldShowFilterBar());
        if (!lo.content.contains(x, y) or self.shelf.book_count == 0) return null;
        var indices: [library_mod.max_books]usize = undefined;
        const visible = self.shelf.queryShelf(self.searchQuery(), &indices);
        if (visible == 0) return null;

        const metrics = lo.shelfMetrics(&self.shelf);
        const rel_x: u16 = x -| 12;
        const rel_y: u16 = y - lo.content.y;
        const cols: usize = @max(metrics.columns, 1);
        const col: usize = @min(rel_x / @max(metrics.cell_width_px, 1), cols - 1);
        const row: usize = rel_y / @max(metrics.cell_height_px, 1);
        const page_off = std.math.mul(usize, self.shelf.page_index, metrics.items_per_page) catch return null;
        const row_off = std.math.mul(usize, row, cols) catch return null;
        const slot = std.math.add(usize, page_off, row_off +| col) catch return null;
        if (slot >= visible) return null;
        return self.shelf.books[indices[slot]].id;
    }

    /// Hit-tests the visible `...` action menu pill on each library grid card or list row.
    pub fn hitTestLibraryBookMenu(self: *const ReaderController, x: u16, y: u16) ?u32 {
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
        const lo = layout_mod.LibraryLayout.computeForShelf(w, h, self.shelf.shouldShowFilterBar());
        if (!lo.content.contains(x, y) or self.shelf.book_count == 0) return null;
        var indices: [library_mod.max_books]usize = undefined;
        const visible = self.shelf.queryShelf(self.searchQuery(), &indices);
        if (visible == 0) return null;

        const metrics = lo.shelfMetrics(&self.shelf);
        const per_page: usize = @max(metrics.items_per_page, 1);
        const start = std.math.mul(usize, self.shelf.page_index, per_page) catch return null;
        const cols: usize = @max(metrics.columns, 1);
        var slot: usize = 0;
        while (slot < per_page and start + slot < visible) : (slot += 1) {
            const menu_r = if (self.shelf.view_mode == .grid)
                layout_mod.LibraryLayout.gridCardMenuRect(lo.gridCardRect(slot % cols, slot / cols, metrics))
            else
                layout_mod.LibraryLayout.listRowMenuRect(lo.listRowRect(slot, metrics));
            if (!menu_r.isEmpty() and menu_r.contains(x, y)) {
                return self.shelf.books[indices[start + slot]].id;
            }
        }
        return null;
    }

    pub fn afterReaderAction(self: *ReaderController, action: ReaderAction) void {
        self.last_reader_action = action;
        if (action == .none) return;
        if (self.engine.progress_dirty) {
            const pos = self.engine.capturePosition(self.now_ts);
            self.persistPosition(pos);
            self.engine.markProgressSaved();
        }
        if (action == .page_changed) {
            _ = self.translate.onPageChanged(self.engine.book_id, self.engine.current_page);
        }
        self.markDirty(self.engine.last_refresh_hint);
    }

    pub fn openBookActionSheet(self: *ReaderController, book_id: u32) bool {
        if (self.shelf.findBook(book_id) == null) return false;
        self.book_sheet = .{ .visible = true, .book_id = book_id, .showing_info = false, .confirming_delete = false };
        self.markDirty(.du_fast);
        return true;
    }

    pub fn closeBookActionSheet(self: *ReaderController) void {
        if (!self.book_sheet.visible) return;
        self.book_sheet = .{};
        self.markDirty(.gc16_full);
    }

    pub fn handleLibraryLongPress(self: *ReaderController, x: u16, y: u16) bool {
        if (self.screen != .library) return false;
        const book_id = self.hitTestLibraryBook(x, y) orelse return false;
        return self.openBookActionSheet(book_id);
    }

    fn deleteBookFromLibrary(self: *ReaderController, book_id: u32) void {
        if (self.engine.book_open and self.engine.book_id == book_id) _ = self.engine.closeBook(self.now_ts);
        self.shelf.removeBook(book_id) catch return;
        position_sync_mod.removeSavedPosition(&self.saved_positions, &self.saved_position_count, book_id);
        self.setStatusNotice("Book removed from library");
        self.settings_dirty = true;
        self.markDirty(.gc16_full);
    }

    fn handleKeyboardTouch(self: *ReaderController, kb_bounds: ui_gfx.Rect, x: u16, y: u16) bool {
        const res = self.kb.handleTouchAt(kb_bounds, @intCast(x), @intCast(y));
        switch (self.kb_target) {
            .none => return false,
            .library_search => switch (res) {
                .none => return true,
                .changed => {
                    self.setSearchQuery(self.kb.text());
                    self.markDirty(.du_fast);
                    return true;
                },
                .done => {
                    self.setSearchQuery(self.kb.text());
                    self.closeKeyboard();
                    self.markDirty(.gc16_full);
                    return true;
                },
                .cancelled => {
                    self.closeKeyboard();
                    self.markDirty(.gc16_full);
                    return true;
                },
            },
            .dict_note => switch (res) {
                .none => return true,
                .changed => {
                    self.markDirty(.du_fast);
                    return true;
                },
                .done => {
                    self.dict_note_submitted = true;
                    self.kb_target = .none;
                    self.kb.clearActiveKey();
                    self.markDirty(.gc16_full);
                    return true;
                },
                .cancelled => {
                    self.dict_note_cancelled = true;
                    self.closeKeyboard();
                    self.markDirty(.gc16_full);
                    return true;
                },
            },
            .in_book_search => switch (res) {
                .none => return true,
                .changed => {
                    self.setInBookQuery(self.kb.text());
                    self.search_query_dirty = true;
                    self.markDirty(.du_fast);
                    return true;
                },
                .done => {
                    self.setInBookQuery(self.kb.text());
                    self.search_query_dirty = true;
                    self.closeKeyboard();
                    self.markDirty(.gc16_full);
                    return true;
                },
                .cancelled => {
                    self.closeKeyboard();
                    self.markDirty(.gc16_full);
                    return true;
                },
            },
        }
    }

    fn stepTocPage(self: *ReaderController, delta: i8) bool {
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
        const lo = layout_mod.TocLayout.compute(w, h, self.engine.rtl_active);
        const per = lo.rowsPerPage();
        const total_pages: usize = @max((self.engine.toc_count + per - 1) / per, 1);
        if (delta > 0 and self.toc_page + 1 < total_pages) {
            self.toc_page += 1;
            self.markDirty(.du_fast);
            return true;
        }
        if (delta < 0 and self.toc_page > 0) {
            self.toc_page -= 1;
            self.markDirty(.du_fast);
            return true;
        }
        return false;
    }

    fn handleTocTap(self: *ReaderController, w: u16, h: u16, x: u16, y: u16) bool {
        const lo = layout_mod.TocLayout.compute(w, h, self.engine.rtl_active);
        if (!lo.drawer.contains(x, y)) {
            self.screen = if (self.engine.book_open) .reading else .library;
            self.markDirty(.gc16_full);
            return true;
        }
        if (!lo.close_btn.isEmpty() and lo.close_btn.contains(x, y)) {
            self.screen = if (self.engine.book_open) .reading else .library;
            self.markDirty(.gc16_full);
            return true;
        }
        if (!lo.footer.isEmpty() and lo.footer.contains(x, y)) {
            if (!lo.prev_pill.isEmpty() and lo.prev_pill.contains(x, y)) return self.stepTocPage(-1);
            if (!lo.next_pill.isEmpty() and lo.next_pill.contains(x, y)) return self.stepTocPage(1);
            return true;
        }
        if (lo.header.contains(x, y) or y < layout_mod.TocLayout.row_top) return true;
        const per = lo.rowsPerPage();
        const total_pages: usize = @max((self.engine.toc_count + per - 1) / per, 1);
        if (self.toc_page >= total_pages) self.toc_page = total_pages - 1;
        const start = self.toc_page * per;
        var slot: usize = 0;
        while (slot < per and start + slot < self.engine.toc_count) : (slot += 1) {
            const row_r = lo.rowRect(slot) orelse break;
            if (row_r.contains(x, y)) {
                _ = self.engine.jumpToToc(start + slot) catch return false;
                self.screen = .reading;
                self.afterReaderAction(.page_changed);
                return true;
            }
        }
        return false;
    }

    fn stepAnnotationsPage(self: *ReaderController, delta: i8) bool {
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
        const lo = layout_mod.AnnotationsLayout.compute(w, h);
        const total = self.annotations.bookmark_count + self.annotations.highlight_count;
        const per = lo.rowsPerPage();
        const total_pages: usize = @max((total + per - 1) / per, 1);
        if (delta > 0 and self.annotations_page + 1 < total_pages) {
            self.annotations_page += 1;
            self.markDirty(.du_fast);
            return true;
        }
        if (delta < 0 and self.annotations_page > 0) {
            self.annotations_page -= 1;
            self.markDirty(.du_fast);
            return true;
        }
        return false;
    }

    fn handleAnnotationsTap(self: *ReaderController, w: u16, h: u16, x: u16, y: u16) bool {
        const lo = layout_mod.AnnotationsLayout.compute(w, h);
        if (lo.hdr.back_pill.contains(x, y)) {
            self.screen = if (self.engine.book_open) .reading else .library;
            self.markDirty(.gc16_full);
            return true;
        }
        if (!lo.footer.isEmpty() and lo.footer.contains(x, y)) {
            if (!lo.prev_pill.isEmpty() and lo.prev_pill.contains(x, y)) return self.stepAnnotationsPage(-1);
            if (!lo.next_pill.isEmpty() and lo.next_pill.contains(x, y)) return self.stepAnnotationsPage(1);
            return true;
        }
        const bm_count = self.annotations.bookmark_count;
        const total = bm_count + self.annotations.highlight_count;
        if (total == 0) return false;
        const per = lo.rowsPerPage();
        const total_pages: usize = @max((total + per - 1) / per, 1);
        if (self.annotations_page >= total_pages) self.annotations_page = total_pages - 1;
        const start = self.annotations_page * per;

        var slot: usize = 0;
        while (slot < per and start + slot < total) : (slot += 1) {
            const row = lo.rowRect(slot) orelse break;
            if (!row.contains(x, y)) continue;
            const item_idx = start + slot;
            const del_r = layout_mod.AnnotationsLayout.deletePillRect(row);
            if (!del_r.isEmpty() and del_r.contains(x, y)) {
                if (item_idx < bm_count) {
                    const id = self.annotations.bookmarks[item_idx].id;
                    self.annotations.removeBookmark(id) catch return false;
                } else {
                    const hl_idx = item_idx - bm_count;
                    const id = self.annotations.highlights[hl_idx].id;
                    self.annotations.removeHighlight(id) catch return false;
                }
                const new_total = self.annotations.bookmark_count + self.annotations.highlight_count;
                const new_pages: usize = @max((new_total + per - 1) / per, 1);
                if (self.annotations_page >= new_pages) self.annotations_page = new_pages - 1;
                self.settings_dirty = true;
                self.markDirty(.gc16_full);
                return true;
            }
            // Jump to annotation's chapter/page.
            const target_book: u32 = if (item_idx < bm_count) self.annotations.bookmarks[item_idx].book_id else self.annotations.highlights[item_idx - bm_count].locator.book_id;
            const target_ch: u16 = if (item_idx < bm_count) self.annotations.bookmarks[item_idx].chapter_index else self.annotations.highlights[item_idx - bm_count].locator.chapter_index;
            const target_pg: u32 = if (item_idx < bm_count) self.annotations.bookmarks[item_idx].page_index else self.annotations.highlights[item_idx - bm_count].locator.page_index;
            if (!self.engine.book_open or (target_book != 0 and self.engine.book_id != target_book)) {
                if (target_book != 0 and self.shelf.findBook(target_book) != null) {
                    self.openBookById(target_book) catch {};
                }
            }
            if (self.engine.book_open) {
                self.engine.current_chapter = target_ch;
                _ = self.engine.jumpToPage(@min(target_pg, self.engine.total_pages -| 1), true, self.settings) catch {};
                self.engine.current_chapter = target_ch;
                self.screen = .reading;
                self.afterReaderAction(.page_changed);
                self.markDirty(.gc16_full);
                return true;
            }
            return false;
        }
        return false;
    }

    fn handleSyncTap(self: *ReaderController, w: u16, h: u16, x: u16, y: u16) bool {
        const lan_active = self.sync.lan_drop.status != .stopped;
        const lo = layout_mod.SyncLayout.compute(w, h, lan_active);
        if (lo.hdr.back_pill.contains(x, y)) {
            self.screen = if (self.engine.book_open) .reading else .library;
            self.markDirty(.gc16_full);
            return true;
        }
        if (!lo.lan_btn.isEmpty() and lo.lan_btn.contains(x, y)) {
            if (lan_active) {
                self.sync.lan_drop.stop();
                self.setStatusNotice("LAN Drop stopped");
            } else {
                const pin: u32 = @intCast((self.now_ts % 899_999) + 100_000);
                self.sync.lan_drop.start(8080, pin);
                self.setStatusNotice("LAN Drop listening on port 8080");
            }
            self.markDirty(.gc16_full);
            return true;
        }
        if (!lo.kosync_btn.isEmpty() and lo.kosync_btn.contains(x, y)) {
            self.kosync_sync_requested = true;
            if (self.engine.book_open) {
                const pos = self.engine.capturePosition(self.now_ts);
                self.persistPosition(pos);
            }
            if (self.sync.kosync.dirty_count > 0) {
                self.setStatusNotice("KOSync sync requested");
            } else {
                self.setStatusNotice("KOSync up to date");
            }
            self.markDirty(.du_fast);
            return true;
        }
        if (!lo.rescan_btn.isEmpty() and lo.rescan_btn.contains(x, y)) {
            self.library_rescan_requested = true;
            if (self.sync.usb_msc.state == .unmounted_needs_rescan) {
                _ = self.sync.usb_msc.runPendingRescan() catch {};
            }
            self.setStatusNotice("Library rescan requested");
            self.markDirty(.du_fast);
            return true;
        }
        if (!lo.opds_refresh_btn.isEmpty() and lo.opds_refresh_btn.contains(x, y)) {
            self.opds_refresh_requested = true;
            if (self.sync.opds.catalog_count == 0) {
                self.setStatusNotice("No OPDS catalog configured");
            } else {
                self.setStatusNotice("OPDS catalog refresh requested");
            }
            self.markDirty(.du_fast);
            return true;
        }
        return false;
    }

    fn stepSearchPage(self: *ReaderController, delta: i8) bool {
        const bs = self.book_search orelse return false;
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
        const lo = layout_mod.InBookSearchLayout.compute(w, h, self.isKeyboardOpen());
        const per = lo.rowsPerPage();
        const total_pages: usize = @max((bs.hit_count + per - 1) / per, 1);
        if (delta > 0 and self.search_page + 1 < total_pages) {
            self.search_page += 1;
            self.markDirty(.du_fast);
            return true;
        }
        if (delta < 0 and self.search_page > 0) {
            self.search_page -= 1;
            self.markDirty(.du_fast);
            return true;
        }
        return false;
    }

    fn handleSearchTap(self: *ReaderController, w: u16, h: u16, x: u16, y: u16) bool {
        const lo = layout_mod.InBookSearchLayout.compute(w, h, self.isKeyboardOpen());
        if (lo.hdr.back_pill.contains(x, y)) {
            self.closeKeyboard();
            self.screen = if (self.engine.book_open) .reading else .library;
            self.markDirty(.gc16_full);
            return true;
        }
        if (!lo.query_box.isEmpty() and lo.query_box.contains(x, y)) {
            self.openKeyboard(.in_book_search, self.inBookQuery(), search_mod.max_query_len, "Search in book...");
            return true;
        }
        if (self.book_search) |bs| {
            if (bs.hit_count > 0) {
                if (!lo.prev_match_pill.isEmpty() and lo.prev_match_pill.contains(x, y)) {
                    const prev_idx = if (bs.active_hit == 0) bs.hit_count - 1 else bs.active_hit - 1;
                    return self.jumpToSearchHitIndex(bs, prev_idx);
                }
                if (!lo.next_match_pill.isEmpty() and lo.next_match_pill.contains(x, y)) {
                    const next_idx = (bs.active_hit + 1) % bs.hit_count;
                    return self.jumpToSearchHitIndex(bs, next_idx);
                }
            }
            if (!lo.footer.isEmpty() and lo.footer.contains(x, y)) {
                if (!lo.prev_page_pill.isEmpty() and lo.prev_page_pill.contains(x, y)) return self.stepSearchPage(-1);
                if (!lo.next_page_pill.isEmpty() and lo.next_page_pill.contains(x, y)) return self.stepSearchPage(1);
                return true;
            }
            if (bs.hit_count > 0) {
                const per = lo.rowsPerPage();
                const total_pages: usize = @max((bs.hit_count + per - 1) / per, 1);
                if (self.search_page >= total_pages) self.search_page = total_pages - 1;
                const start = self.search_page * per;
                var slot: usize = 0;
                while (slot < per and start + slot < bs.hit_count) : (slot += 1) {
                    const row = lo.rowRect(slot) orelse break;
                    if (row.contains(x, y)) {
                        return self.jumpToSearchHitIndex(bs, start + slot);
                    }
                }
            }
        }
        return false;
    }

    fn jumpToSearchHitIndex(self: *ReaderController, bs: *const search_mod.InBookSearch, hit_idx: usize) bool {
        if (hit_idx >= bs.hit_count) return false;
        const hit = &bs.hits[hit_idx];
        self.search_jump_hit = hit_idx;
        if (self.engine.book_open) {
            self.engine.current_chapter = hit.spine_index;
            _ = self.engine.jumpToPage(@min(hit.page_index, self.engine.total_pages -| 1), true, self.settings) catch {};
            self.engine.current_chapter = hit.spine_index;
        }
        self.closeKeyboard();
        self.screen = .reading;
        self.afterReaderAction(.page_changed);
        self.markDirty(.gc16_full);
        return true;
    }

    fn handleBookSheetTap(self: *ReaderController, w: u16, h: u16, x: u16, y: u16) bool {
        const slo = layout_mod.BookActionSheetLayout.compute(w, h, self.book_sheet.showing_info);
        if (!slo.sheet.contains(x, y)) {
            self.closeBookActionSheet();
            return true;
        }
        const bid = self.book_sheet.book_id;
        if (self.book_sheet.confirming_delete) {
            if (slo.confirm_cancel_pill.contains(x, y)) {
                self.book_sheet.confirming_delete = false;
                self.markDirty(.du_fast);
                return true;
            }
            if (slo.confirm_delete_pill.contains(x, y)) {
                self.deleteBookFromLibrary(bid);
                self.closeBookActionSheet();
                return true;
            }
            return true;
        }
        if (self.book_sheet.showing_info) {
            if (slo.close_pill.contains(x, y)) self.closeBookActionSheet();
            return true;
        }
        for (slo.action_pills, 0..) |r, idx| {
            if (!r.contains(x, y)) continue;
            switch (idx) {
                0 => {
                    self.closeBookActionSheet();
                    self.openBookById(bid) catch return false;
                },
                1 => {
                    if (self.shelf.findBook(bid)) |b| {
                        const added = self.annotations.toggleBookmark(b.id, 0, b.current_page, b.title(), self.now_ts) catch false;
                        self.setStatusNotice(if (added) "Bookmarked" else "Bookmark removed");
                        self.settings_dirty = true;
                    }
                    self.closeBookActionSheet();
                },
                2 => {
                    self.book_sheet.showing_info = true;
                    self.markDirty(.du_fast);
                },
                else => {
                    self.book_sheet.confirming_delete = true;
                    self.markDirty(.du_fast);
                },
            }
            return true;
        }
        return true;
    }

    fn handleLibraryTap(self: *ReaderController, x: u16, y: u16) bool {
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
        if (self.book_sheet.visible) return self.handleBookSheetTap(w, h, x, y);
        const lo = layout_mod.LibraryLayout.computeForShelf(w, h, self.shelf.shouldShowFilterBar());

        // Header controls hit-tested via LibraryLayout.
        if (lo.header.contains(x, y)) {
            if (lo.home_pill.contains(x, y)) {
                self.home_requested = true;
                return true;
            }
            if (self.searchQuery().len > 0 and !lo.search_clear_btn.isEmpty() and lo.search_clear_btn.contains(x, y)) {
                self.clearSearchQuery();
                self.markDirty(.gc16_full);
                return true;
            }
            if (!lo.search_box.isEmpty() and lo.search_box.contains(x, y)) {
                self.openKeyboard(.library_search, self.searchQuery(), 64, "Search title or author...");
                return true;
            }
            if (lo.view_pill.contains(x, y)) {
                self.shelf.setViewMode(if (self.shelf.view_mode == .grid) .list else .grid);
                self.markDirty(.gc16_full);
                return true;
            }
            if (lo.sort_pill.contains(x, y)) {
                const next_sort: library_mod.SortKey = switch (self.shelf.sort_key) {
                    .recent => .title_asc,
                    .title_asc => .author_asc,
                    .author_asc => .progress_desc,
                    else => .recent,
                };
                self.shelf.setSortKey(next_sort);
                self.markDirty(.gc16_full);
                return true;
            }
            return false;
        }

        // Format & collection tabs strip hit-tested via LibraryLayout.
        if (!lo.tabs_bar.isEmpty() and lo.tabs_bar.contains(x, y)) {
            if (lo.all_tab.contains(x, y)) {
                self.shelf.setFilter(.all);
                self.markDirty(.gc16_full);
                return true;
            }
            if (!lo.epub_tab.isEmpty() and lo.epub_tab.contains(x, y)) {
                self.shelf.setFilter(.{ .format = .epub });
                self.markDirty(.gc16_full);
                return true;
            }
            if (!lo.cbz_tab.isEmpty() and lo.cbz_tab.contains(x, y)) {
                self.shelf.setFilter(.{ .format = .cbz });
                self.markDirty(.gc16_full);
                return true;
            }
            if (!lo.pdf_tab.isEmpty() and lo.pdf_tab.contains(x, y)) {
                self.shelf.setFilter(.{ .format = .pdf });
                self.markDirty(.gc16_full);
                return true;
            }
            if (!lo.rbook_tab.isEmpty() and lo.rbook_tab.contains(x, y)) {
                self.shelf.setFilter(.{ .format = .rbook });
                self.markDirty(.gc16_full);
                return true;
            }
            var tab_x: u16 = lo.tabsRightEdge() +| 8;
            for (self.shelf.collections) |col| {
                if (!col.active) continue;
                const tab_r = lo.collectionTabRect(tab_x, col.name_len) orelse break;
                if (tab_r.contains(x, y)) {
                    self.shelf.setFilter(.{ .collection = col.id });
                    self.markDirty(.gc16_full);
                    return true;
                }
                tab_x = tab_r.right() +| 8;
            }
            return false;
        }

        // Footer touch pagination (< Prev / Next >).
        if (!lo.footer.isEmpty() and lo.footer.contains(x, y)) {
            if (!lo.prev_page_pill.isEmpty() and lo.prev_page_pill.contains(x, y)) return self.prevLibraryPage();
            if (!lo.next_page_pill.isEmpty() and lo.next_page_pill.contains(x, y)) return self.nextLibraryPage();
            return false;
        }

        // Visible `...` menu button opens BookActionSheet on single tap.
        if (self.hitTestLibraryBookMenu(x, y)) |menu_book_id| {
            return self.openBookActionSheet(menu_book_id);
        }

        // Book shelf cards hit-tested via LibraryLayout.
        const book_id = self.hitTestLibraryBook(x, y) orelse return false;
        self.openBookById(book_id) catch return false;
        return true;
    }

    pub fn handleSettingsSliderDrag(self: *ReaderController, x: u16, y: u16) bool {
        return settings_input_mod.handleSettingsSliderDrag(self, x, y);
    }

    fn handleSettingsTap(self: *ReaderController, x: u16, y: u16) bool {
        return settings_input_mod.handleSettingsTap(self, x, y);
    }

    fn persistPosition(self: *ReaderController, pos: SavedPosition) void {
        position_sync_mod.persistPosition(self, pos);
    }

    pub fn markDirty(self: *ReaderController, hint: RefreshHint) void {
        self.needs_redraw = true;
        if (@backingInt(hint) > @backingInt(self.pending_refresh)) {
            self.pending_refresh = hint;
        }
    }
};

fn mapBookFormat(fmt: BookFormat) DocumentFormat {
    return switch (fmt) {
        .epub => .epub,
        .cbz => .cbz,
        .cbr => .cbr,
        .manga => .manga,
        .longstrip => .longstrip,
        .pdf => .pdf,
        .txt => .txt,
        .rbook => .rbook,
        .djvu => .djvu,
    };
}

test "controller end-to-end shelf open, turn pages, bookmark, suspend, and resume" {
    var ctrl = ReaderController.init();
    ctrl.setClockSec(2000);
    _ = try ctrl.shelf.addBook(.{
        .id = 101,
        .title = "Berserk Vol 1",
        .author = "Kentaro Miura",
        .format = .manga,
        .total_pages = 220,
    });

    try ctrl.openBookById(101);
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expect(ctrl.engine.rtl_active);

    // RTL manga left-tap advances to page 1 and persists to shelf + KOSync queue.
    try std.testing.expect(ctrl.handleTap(120, 700));
    try std.testing.expectEqual(@as(u32, 1), ctrl.engine.current_page);
    try std.testing.expectEqual(@as(u32, 1), ctrl.shelf.findBook(101).?.current_page);
    try std.testing.expectEqual(@as(usize, 1), ctrl.sync.kosync.dirty_count);

    // Bookmark current page.
    try std.testing.expect(try ctrl.toggleCurrentPageBookmark("Opening panel"));
    try std.testing.expect(ctrl.annotations.isPageBookmarked(101, 1));

    // Close and reopen restores page 1.
    ctrl.setClockSec(2050);
    ctrl.closeCurrentBook();
    try std.testing.expectEqual(Screen.library, ctrl.screen);

    try ctrl.openBookById(101);
    try std.testing.expectEqual(@as(u32, 1), ctrl.engine.current_page);
}

test "controller KOSync conflict modal and USB-MSC write lock" {
    var ctrl = ReaderController.init();
    ctrl.sync.kosync.policy = .ask_user;
    _ = try ctrl.shelf.addBook(.{ .id = 5, .title = "Dune", .format = .epub, .total_pages = 400 });

    // USB host mount blocks opening books until ejected.
    ctrl.sync.usb_msc.onHostMount();
    try std.testing.expectError(error.LibraryLockedByUsb, ctrl.openBookById(5));
    ctrl.sync.usb_msc.onHostEject();
    ctrl.onTick(16);
    try std.testing.expectEqual(sync_mod.UsbMscState.ready, ctrl.sync.usb_msc.state);

    try ctrl.openBookById(5);
    const remote = ProgressSnapshot.make(5, "hash5", 120, 300, 3000, "phone");
    try std.testing.expectEqual(SyncAction.conflict_pending, ctrl.applyRemoteKosync(remote));
    try std.testing.expectEqual(Screen.kosync_conflict, ctrl.screen);

    // Tapping outside conflict buttons is ignored; tapping Use Remote resolves.
    try std.testing.expect(!ctrl.handleTap(40, 40));
    try std.testing.expectEqual(Screen.kosync_conflict, ctrl.screen);
    const cf = layout_mod.ConflictLayout.compute(ctrl.engine.viewport_w, ctrl.engine.viewport_h);
    try std.testing.expect(ctrl.handleTap(cf.use_remote_pill.x + cf.use_remote_pill.w / 2, cf.use_remote_pill.y + cf.use_remote_pill.h / 2));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expectEqual(@as(u32, 120), ctrl.engine.current_page);
}

test "controller grid tap, TOC tap, pinch zoom, and NPU tick/suspend/resume" {
    const MockNpu = struct {
        polls: u8 = 0,
        cancels: u8 = 0,
        fn avail(_: *anyopaque, _: translate_mod.Language, _: translate_mod.Language) translate_mod.NpuAvailability {
            return .available;
        }
        fn submit(ctx: *anyopaque, _: translate_mod.TranslateJobRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.polls = 0;
            return true;
        }
        fn poll(ctx: *anyopaque, out: []translate_mod.TranslatedBubble) translate_mod.PollOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.polls += 1;
            out[0] = TranslateOverlay.makeBubble(1, .{ .x = 50, .y = 50, .w = 100, .h = 80 }, "Hi", "Hello", 90, false);
            return .{ .completed = 1 };
        }
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancels += 1;
        }
    };

    var npu = MockNpu{};
    var ctrl = ReaderController.init();
    ctrl.translate.setBackend(.{
        .ctx = &npu,
        .availability_fn = MockNpu.avail,
        .submit_fn = MockNpu.submit,
        .poll_fn = MockNpu.poll,
        .cancel_fn = MockNpu.cancel,
    });
    _ = try ctrl.shelf.addBook(.{ .id = 77, .title = "Tap Open", .format = .cbz, .total_pages = 40 });

    // Library tap on first grid cell (y >= 118) opens book 77; header pill toggles view mode.
    try std.testing.expect(ctrl.handleTap(ctrl.engine.viewport_w - 200, 32));
    try std.testing.expectEqual(library_mod.ViewMode.list, ctrl.shelf.view_mode);
    try std.testing.expect(ctrl.handleTap(ctrl.engine.viewport_w - 200, 32));
    try std.testing.expectEqual(library_mod.ViewMode.grid, ctrl.shelf.view_mode);
    try std.testing.expect(ctrl.handleTap(80, 180));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expectEqual(@as(u32, 77), ctrl.engine.book_id);

    // TOC navigation via screen tap (rows start at y=72, pitch=54px -> row 1 is y=126..179).
    try ctrl.engine.addTocEntry("Ch 1", 0, 0, 0);
    try ctrl.engine.addTocEntry("Ch 2", 1, 20, 0);
    ctrl.navigate(.toc);
    // Tap outside TOC drawer closes back to reading without changing page.
    try std.testing.expect(ctrl.handleTap(900, 300));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    ctrl.navigate(.toc);
    try std.testing.expect(ctrl.handleTap(200, 140));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expectEqual(@as(u32, 20), ctrl.engine.current_page);

    // Reading HUD toolbar tap opens Reading Settings, < BACK returns to reading.
    ctrl.engine.hud_visible = true;
    try std.testing.expect(ctrl.handleTap(960, 28));
    try std.testing.expectEqual(Screen.settings, ctrl.screen);
    try std.testing.expect(ctrl.handleTap(80, 32));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);

    // Pinch zoom and double-tap reset.
    try std.testing.expect(ctrl.handlePinch(1500));
    try std.testing.expectEqual(@as(u16, 150), ctrl.engine.zoom.scale_pct);
    try std.testing.expect(ctrl.handleDoubleTap(400, 400));
    try std.testing.expect(!ctrl.engine.zoom.isZoomed());

    // NPU translate toggle + tick -> ready.
    try std.testing.expectEqual(OverlayStatus.detecting_bubbles, ctrl.toggleTranslateOverlay());
    ctrl.onTick(16);
    try std.testing.expectEqual(OverlayStatus.ready, ctrl.translate.status);
    try std.testing.expectEqual(@as(usize, 1), ctrl.translate.bubble_count);

    // Settings updates mark hardware flags dirty.
    ctrl.frontlight_dirty = false;
    ctrl.cadence_dirty = false;
    ctrl.updateFrontlightPreset(.night_amber);
    ctrl.updateGc16Cadence(8);
    try std.testing.expect(ctrl.frontlight_dirty);
    try std.testing.expect(ctrl.cadence_dirty);

    // Suspend & resume clean lifecycle.
    ctrl.onSuspend();
    ctrl.onResume();
    try std.testing.expectEqual(RefreshHint.gc16_full, ctrl.takePendingRefresh());
    try std.testing.expectEqual(RefreshHint.none, ctrl.takePendingRefresh());
}

test "controller persistPosition sends real KOSync doc hash and skips unset books" {
    const sync_proto = @import("sync_protocol.zig");
    var ctrl = ReaderController.init();
    ctrl.setClockSec(5000);

    // 1. Explicit 16-byte content_hash encodes as exact 32-hex document hash.
    const explicit_hash: [16]u8 = .{
        0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x23, 0x45, 0x67,
        0x89, 0xAB, 0xCD, 0xEF, 0x10, 0x20, 0x30, 0x40,
    };
    _ = try ctrl.shelf.addBook(.{
        .id = 201,
        .title = "Alice",
        .author = "Carroll",
        .format = .epub,
        .total_pages = 50,
        .content_hash = explicit_hash,
    });
    try ctrl.openBookById(201);
    try std.testing.expect(ctrl.handleButton(.page_next));
    try std.testing.expectEqual(@as(usize, 1), ctrl.sync.kosync.dirty_count);
    try std.testing.expectEqualStrings("deadbeef0123456789abcdef10203040", ctrl.sync.kosync.dirty_queue[0].docHash());

    var json_buf: [256]u8 = undefined;
    const enc = try sync_proto.encodeKosyncJson(ctrl.sync.kosync.dirty_queue[0], &json_buf);
    const dec = try sync_proto.decodeKosyncJson(enc);
    try std.testing.expectEqualStrings("deadbeef0123456789abcdef10203040", dec.document());

    // 2. Book with metadata but zero content_hash derives deterministic 32-hex hash (never "").
    ctrl.sync.kosync.dirty_count = 0;
    _ = try ctrl.shelf.addBook(.{
        .id = 202,
        .title = "Dune",
        .author = "Frank Herbert",
        .format = .epub,
        .total_pages = 100,
    });
    try ctrl.openBookById(202);
    try std.testing.expect(ctrl.handleButton(.page_next));
    try std.testing.expectEqual(@as(usize, 1), ctrl.sync.kosync.dirty_count);
    try std.testing.expectEqual(@as(usize, 32), ctrl.sync.kosync.dirty_queue[0].docHash().len);

    // 3. Book with empty metadata and zero content_hash skips KOSync enqueue.
    ctrl.sync.kosync.dirty_count = 0;
    _ = try ctrl.shelf.addBook(.{
        .id = 203,
        .title = "",
        .author = "",
        .path = "",
        .format = .epub,
        .total_pages = 10,
    });
    try ctrl.openBookById(203);
    try std.testing.expect(ctrl.handleButton(.page_next));
    try std.testing.expectEqual(@as(usize, 0), ctrl.sync.kosync.dirty_count);

    // 4. setChapterHeading truncates multi-byte UTF-8 cleanly at codepoint boundary.
    var long_utf8_buf: [82]u8 = @splat('a');
    @memcpy(long_utf8_buf[79..82], "\xE2\x80\x94");
    const long_utf8: []const u8 = &long_utf8_buf;
    ctrl.setChapterHeading(long_utf8);
    try std.testing.expectEqual(@as(usize, 79), ctrl.chapterHeading().len);
}

test "controller 3-tab KOReader settings hitboxes: Typography, Layout, Display, and Tap Zones" {
    var ctrl = ReaderController.init();
    ctrl.setViewport(1072, 1448);
    ctrl.navigate(.settings);
    const lo = layout_mod.SettingsLayout.compute(1072, 1448);

    // Tab 0: Typography (Font Family, Font Size [- +], Bold Contrast).
    try std.testing.expectEqual(layout_mod.SettingsTab.typography, ctrl.settings_tab);
    try std.testing.expect(ctrl.handleTap(lo.font_pills[2].x + 10, lo.font_pills[2].y + 10));
    try std.testing.expectEqual(settings_mod.FontFamily.monospace, ctrl.settings.font_family);
    try std.testing.expect(ctrl.reflow_dirty and ctrl.settings_dirty);

    try std.testing.expect(ctrl.handleTap(lo.font_size_row.inc_pill.x + 10, lo.font_size_row.inc_pill.y + 10));
    try std.testing.expectEqual(@as(u8, 18), ctrl.settings.font_size_pt);
    try std.testing.expect(ctrl.handleTap(lo.font_size_row.dec_pill.x + 10, lo.font_size_row.dec_pill.y + 10));
    try std.testing.expectEqual(@as(u8, 16), ctrl.settings.font_size_pt);

    try std.testing.expect(ctrl.handleTap(lo.bold_row.x + 20, lo.bold_row.y + 20));
    try std.testing.expect(ctrl.settings.font_bold);

    // Tab 1: Layout (Margin Presets, H-Margin, V-Margin, Line Spacing, Paragraph Gap, Alignment).
    try std.testing.expect(ctrl.handleTap(lo.tab_pills[1].x + 10, lo.tab_pills[1].y + 10));
    try std.testing.expectEqual(layout_mod.SettingsTab.layout, ctrl.settings_tab);

    // 1-tap Margin Presets: Narrow 24/32, Balanced 56/56, Wide 96/80.
    try std.testing.expect(ctrl.handleTap(lo.margin_preset_pills[0].x + 10, lo.margin_preset_pills[0].y + 10));
    try std.testing.expectEqual(@as(u16, 24), ctrl.settings.margins.left);
    try std.testing.expectEqual(@as(u16, 32), ctrl.settings.margins.top);
    try std.testing.expect(ctrl.handleTap(lo.margin_preset_pills[2].x + 10, lo.margin_preset_pills[2].y + 10));
    try std.testing.expectEqual(@as(u16, 96), ctrl.settings.margins.left);
    try std.testing.expectEqual(@as(u16, 80), ctrl.settings.margins.top);
    try std.testing.expect(ctrl.handleTap(lo.margin_preset_pills[1].x + 10, lo.margin_preset_pills[1].y + 10));
    try std.testing.expectEqual(@as(u16, 56), ctrl.settings.margins.left);
    try std.testing.expectEqual(@as(u16, 56), ctrl.settings.margins.top);

    try std.testing.expect(ctrl.handleTap(lo.margin_h_row.inc_pill.x + 10, lo.margin_h_row.inc_pill.y + 10));
    try std.testing.expectEqual(@as(u16, 64), ctrl.settings.margins.left);
    try std.testing.expect(ctrl.handleTap(lo.margin_v_row.dec_pill.x + 10, lo.margin_v_row.dec_pill.y + 10));
    try std.testing.expectEqual(@as(u16, 48), ctrl.settings.margins.top);
    try std.testing.expect(ctrl.handleTap(lo.line_space_row.inc_pill.x + 10, lo.line_space_row.inc_pill.y + 10));
    try std.testing.expectEqual(@as(u16, 145), ctrl.settings.line_spacing_pct);
    try std.testing.expect(ctrl.handleTap(lo.para_gap_row.inc_pill.x + 10, lo.para_gap_row.inc_pill.y + 10));
    try std.testing.expectEqual(@as(u8, 16), ctrl.settings.para_spacing_px);
    try std.testing.expect(ctrl.handleTap(lo.align_pills[1].x + 10, lo.align_pills[1].y + 10));
    try std.testing.expectEqual(settings_mod.TextAlignment.left, ctrl.settings.text_align);
    try std.testing.expect(!ctrl.settings.isJustified());

    // Tab 2: Display (GC16, Footer, Status Bar, Tap Zones - no dark mode row).
    try std.testing.expect(ctrl.handleTap(lo.tab_pills[2].x + 10, lo.tab_pills[2].y + 10));
    try std.testing.expectEqual(layout_mod.SettingsTab.display, ctrl.settings_tab);

    try std.testing.expect(ctrl.handleTap(lo.gc16_pills[3].x + 10, lo.gc16_pills[3].y + 10));
    try std.testing.expectEqual(@as(u8, 12), ctrl.settings.gc16_cadence);
    try std.testing.expect(ctrl.handleTap(lo.footer_pills[2].x + 10, lo.footer_pills[2].y + 10));
    try std.testing.expectEqual(settings_mod.FooterStyle.hidden, ctrl.settings.effectiveFooterStyle());
    try std.testing.expect(ctrl.handleTap(lo.footer_pills[0].x + 10, lo.footer_pills[0].y + 10));
    try std.testing.expectEqual(settings_mod.FooterStyle.full, ctrl.settings.effectiveFooterStyle());
    try std.testing.expect(ctrl.handleTap(lo.status_bar_pills[1].x + 10, lo.status_bar_pills[1].y + 10));
    try std.testing.expect(!ctrl.settings.show_status_bar);
    try std.testing.expect(ctrl.handleTap(lo.tap_zone_pills[1].x + 10, lo.tap_zone_pills[1].y + 10));
    try std.testing.expectEqual(settings_mod.TapZoneLayout.one_hand_left, ctrl.settings.tap_zone_layout);

    // Active One-Hand Left thumb tap-zone routing: 0..45% next, 45..75% prev, 75..100% HUD!
    _ = try ctrl.shelf.addBook(.{ .id = 301, .title = "TapZone Book", .format = .epub, .total_pages = 20 });
    try ctrl.openBookById(301);
    try std.testing.expect(ctrl.handleTap(120, 700)); // 11% -> next
    try std.testing.expectEqual(@as(u32, 1), ctrl.engine.current_page);
    try std.testing.expect(ctrl.handleTap(620, 700)); // 58% -> prev
    try std.testing.expectEqual(@as(u32, 0), ctrl.engine.current_page);
    try std.testing.expect(ctrl.handleTap(920, 700)); // 86% -> HUD toggle
    try std.testing.expect(ctrl.engine.hud_visible);
    ctrl.engine.hud_visible = false;

    // One-Hand Right: left 0..25% toggles HUD, 25..55% goes prev, 55..100% goes next.
    ctrl.settings.tap_zone_layout = .one_hand_right;
    try std.testing.expect(ctrl.handleTap(750, 700));
    try std.testing.expectEqual(@as(u32, 1), ctrl.engine.current_page);
    try std.testing.expect(ctrl.handleTap(120, 700));
    try std.testing.expect(ctrl.engine.hud_visible);
    try std.testing.expect(ctrl.handleTap(430, 700));
    try std.testing.expectEqual(@as(u32, 0), ctrl.engine.current_page);

    // Top-right dog-ear corner tap toggles bookmark on active page.
    const rlo = layout_mod.ReadingLayout.computeForSettings(1072, 1448, ctrl.settings, false);
    try std.testing.expect(ctrl.handleTap(rlo.dogear_zone.x + 12, rlo.dogear_zone.y + 12));
    try std.testing.expect(ctrl.annotations.isPageBookmarked(301, 0));
    try std.testing.expect(ctrl.handleTap(rlo.dogear_zone.x + 12, rlo.dogear_zone.y + 12));
    try std.testing.expect(!ctrl.annotations.isPageBookmarked(301, 0));

    // Footer tap cycles Page X/Y -> % -> ~N min left -> Clock + Battery -> Page X/Y.
    try std.testing.expectEqual(settings_mod.FooterInfoMode.page_count, ctrl.settings.footer_info_mode);
    try std.testing.expect(ctrl.handleTap(rlo.footer_hit.x + 20, rlo.footer_hit.y + 10));
    try std.testing.expectEqual(settings_mod.FooterInfoMode.percent, ctrl.settings.footer_info_mode);
    try std.testing.expect(ctrl.handleTap(rlo.footer_hit.x + 20, rlo.footer_hit.y + 10));
    try std.testing.expectEqual(settings_mod.FooterInfoMode.time_left, ctrl.settings.footer_info_mode);
    try std.testing.expect(ctrl.handleTap(rlo.footer_hit.x + 20, rlo.footer_hit.y + 10));
    try std.testing.expectEqual(settings_mod.FooterInfoMode.clock_battery, ctrl.settings.footer_info_mode);
    try std.testing.expect(ctrl.handleTap(rlo.footer_hit.x + 20, rlo.footer_hit.y + 10));
    try std.testing.expectEqual(settings_mod.FooterInfoMode.page_count, ctrl.settings.footer_info_mode);
}

test "controller library long-press Book Action Sheet (Open / Bookmark / Info / Delete)" {
    var ctrl = ReaderController.init();
    ctrl.setViewport(1072, 1448);
    _ = try ctrl.shelf.addBook(.{ .id = 401, .title = "Frankenstein", .author = "Mary Shelley", .format = .epub, .total_pages = 180 });
    _ = try ctrl.shelf.addBook(.{ .id = 402, .title = "Dracula", .author = "Bram Stoker", .format = .epub, .total_pages = 240 });

    // Long-press on first card opens Book Action Sheet.
    try std.testing.expect(ctrl.handleLibraryLongPress(120, 220));
    try std.testing.expect(ctrl.book_sheet.visible);
    const target_id = ctrl.book_sheet.book_id;
    const slo = layout_mod.BookActionSheetLayout.compute(1072, 1448, false);

    // 1. Tap Bookmark action -> toggles bookmark and dismisses sheet.
    try std.testing.expect(ctrl.handleTap(slo.action_pills[1].x + 20, slo.action_pills[1].y + 10));
    try std.testing.expect(!ctrl.book_sheet.visible);
    try std.testing.expect(ctrl.annotations.isPageBookmarked(target_id, 0));

    // 2. Re-open -> tap Info -> switches to info view -> tap Close dismisses.
    try std.testing.expect(ctrl.handleLibraryLongPress(120, 220));
    try std.testing.expect(ctrl.handleTap(slo.action_pills[2].x + 20, slo.action_pills[2].y + 10));
    try std.testing.expect(ctrl.book_sheet.visible and ctrl.book_sheet.showing_info);
    const ilo = layout_mod.BookActionSheetLayout.compute(1072, 1448, true);
    try std.testing.expect(ctrl.handleTap(ilo.close_pill.x + 20, ilo.close_pill.y + 10));
    try std.testing.expect(!ctrl.book_sheet.visible);

    // 3. Re-open -> tap Delete -> opens confirmation dialog -> Cancel aborts -> Confirm Delete removes book.
    try std.testing.expect(ctrl.handleLibraryLongPress(120, 220));
    try std.testing.expect(ctrl.handleTap(slo.action_pills[3].x + 20, slo.action_pills[3].y + 10));
    try std.testing.expect(ctrl.book_sheet.visible and ctrl.book_sheet.confirming_delete);
    try std.testing.expectEqual(@as(usize, 2), ctrl.shelf.book_count);

    // Cancel returns to action menu without deleting.
    try std.testing.expect(ctrl.handleTap(slo.confirm_cancel_pill.x + 12, slo.confirm_cancel_pill.y + 12));
    try std.testing.expect(ctrl.book_sheet.visible and !ctrl.book_sheet.confirming_delete);
    try std.testing.expectEqual(@as(usize, 2), ctrl.shelf.book_count);

    // Confirm Delete removes the book cleanly.
    try std.testing.expect(ctrl.handleTap(slo.action_pills[3].x + 20, slo.action_pills[3].y + 10));
    try std.testing.expect(ctrl.book_sheet.confirming_delete);
    try std.testing.expect(ctrl.handleTap(slo.confirm_delete_pill.x + 12, slo.confirm_delete_pill.y + 12));
    try std.testing.expect(!ctrl.book_sheet.visible);
    try std.testing.expectEqual(@as(usize, 1), ctrl.shelf.book_count);
    try std.testing.expect(ctrl.shelf.findBook(target_id) == null);
}

test "controller library search keyboard, format pills, pagination, menu pill, TOC/Annotations/Sync/Conflict/Zoom" {
    var ctrl = ReaderController.init();
    ctrl.setViewport(1072, 1408);
    ctrl.setClockSec(1000);

    // Populate 14 books across EPUB, CBZ, PDF, RBOOK to span multiple library pages.
    const fmts = [_]BookFormat{ .epub, .cbz, .pdf, .rbook };
    for (0..14) |i| {
        var tbuf: [32]u8 = undefined;
        const title = std.fmt.bufPrint(&tbuf, "Volume {d}", .{i + 1}) catch "Vol";
        _ = try ctrl.shelf.addBook(.{
            .id = @intCast(500 + i),
            .title = title,
            .author = if (i == 0) "Frank Herbert" else "Author",
            .format = fmts[i % fmts.len],
            .total_pages = 100,
        });
    }

    const lib_lo = layout_mod.LibraryLayout.computeForShelf(1072, 1408, ctrl.shelf.shouldShowFilterBar());

    // 1. Library swipe & touch pagination.
    try std.testing.expect(ctrl.libraryTotalPages() >= 2);
    try std.testing.expect(ctrl.handleTap(lib_lo.next_page_pill.x + 10, lib_lo.next_page_pill.y + 10));
    try std.testing.expectEqual(@as(usize, 1), ctrl.shelf.page_index);
    try std.testing.expect(ctrl.handleSwipe(.right));
    try std.testing.expectEqual(@as(usize, 0), ctrl.shelf.page_index);
    try std.testing.expect(ctrl.handleSwipe(.left));
    try std.testing.expectEqual(@as(usize, 1), ctrl.shelf.page_index);
    try std.testing.expect(ctrl.handleTap(lib_lo.prev_page_pill.x + 10, lib_lo.prev_page_pill.y + 10));
    try std.testing.expectEqual(@as(usize, 0), ctrl.shelf.page_index);

    // 2. Format filter pills: PDF and RBOOK.
    try std.testing.expect(ctrl.handleTap(lib_lo.pdf_tab.x + 10, lib_lo.pdf_tab.y + 10));
    try std.testing.expectEqual(library_mod.FilterMode{ .format = .pdf }, ctrl.shelf.filter);
    try std.testing.expect(ctrl.handleTap(lib_lo.rbook_tab.x + 10, lib_lo.rbook_tab.y + 10));
    try std.testing.expectEqual(library_mod.FilterMode{ .format = .rbook }, ctrl.shelf.filter);
    try std.testing.expect(ctrl.handleTap(lib_lo.all_tab.x + 10, lib_lo.all_tab.y + 10));
    try std.testing.expectEqual(library_mod.FilterMode.all, ctrl.shelf.filter);

    // 3. Visible `...` menu button opens BookActionSheet on single tap.
    const metrics = lib_lo.shelfMetrics(&ctrl.shelf);
    const card0 = lib_lo.gridCardRect(0, 0, metrics);
    const menu0 = layout_mod.LibraryLayout.gridCardMenuRect(card0);
    try std.testing.expect(!menu0.isEmpty());
    try std.testing.expect(ctrl.handleTap(menu0.x + 8, menu0.y + 8));
    try std.testing.expect(ctrl.book_sheet.visible);
    ctrl.closeBookActionSheet();

    // 4. Library search box opens VirtualKeyboard, live-filters, and `[X]` clears.
    try std.testing.expect(ctrl.handleTap(lib_lo.search_box.x + 20, lib_lo.search_box.y + 12));
    try std.testing.expect(ctrl.isKeyboardOpen());
    try std.testing.expectEqual(KeyboardTarget.library_search, ctrl.kb_target);
    const kb_bounds = ui_gfx.keyboard.KeyboardState.defaultBoundsFor(1072, 1408);
    const kblo = ui_gfx.keyboard.KeyboardState.computeLayout(kb_bounds);
    // Tap 'f' (row 1, col 3 -> key index 13) then DONE (key index 31).
    const f_key = kblo.keys[13].rect;
    const done_key = kblo.keys[31].rect;
    try std.testing.expect(ctrl.handleTap(f_key.x + f_key.w / 2, f_key.y + f_key.h / 2));
    try std.testing.expectEqualStrings("f", ctrl.searchQuery());
    try std.testing.expect(ctrl.handleTap(done_key.x + done_key.w / 2, done_key.y + done_key.h / 2));
    try std.testing.expect(!ctrl.isKeyboardOpen());
    try std.testing.expectEqualStrings("f", ctrl.searchQuery());
    // Clear via [X] button.
    try std.testing.expect(ctrl.handleTap(lib_lo.search_clear_btn.x + 8, lib_lo.search_clear_btn.y + 8));
    try std.testing.expectEqualStrings("", ctrl.searchQuery());

    // 5. Open book -> TOC pagination (>25 entries) + Close button.
    try ctrl.openBookById(500);
    for (0..32) |ti| {
        var cbuf: [24]u8 = undefined;
        const ctitle = std.fmt.bufPrint(&cbuf, "Chapter {d}", .{ti + 1}) catch "Ch";
        try ctrl.engine.addTocEntry(ctitle, @intCast(ti), @intCast(ti * 3), 0);
    }
    ctrl.navigate(.toc);
    const toc_lo = layout_mod.TocLayout.compute(1072, 1408, false);
    try std.testing.expect(ctrl.handleTap(toc_lo.next_pill.x + 10, toc_lo.next_pill.y + 10));
    try std.testing.expectEqual(@as(usize, 1), ctrl.toc_page);
    // Tap row 0 on page 1 -> jumps to entry at index `rowsPerPage()`.
    const expected_idx = toc_lo.rowsPerPage();
    const row0 = toc_lo.rowRect(0).?;
    try std.testing.expect(ctrl.handleTap(row0.x + 20, row0.y + 12));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expectEqual(@as(u16, @intCast(expected_idx)), ctrl.engine.current_chapter);
    // Re-open TOC and tap [X] Close button.
    ctrl.navigate(.toc);
    try std.testing.expect(ctrl.handleTap(toc_lo.close_btn.x + 10, toc_lo.close_btn.y + 10));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);

    // 6. Annotations jump, delete, and pagination.
    for (0..18) |ai| {
        _ = try ctrl.annotations.addBookmark(500, 0, @intCast(ai * 2 + 1), "BM", 1000 + ai);
    }
    ctrl.navigate(.annotations);
    const ann_lo = layout_mod.AnnotationsLayout.compute(1072, 1408);
    try std.testing.expect(ctrl.handleTap(ann_lo.next_pill.x + 10, ann_lo.next_pill.y + 10));
    try std.testing.expectEqual(@as(usize, 1), ctrl.annotations_page);
    // Tap [Del] on first item of page 1.
    const ann_row0 = ann_lo.rowRect(0).?;
    const del0 = layout_mod.AnnotationsLayout.deletePillRect(ann_row0);
    try std.testing.expect(ctrl.handleTap(del0.x + 10, del0.y + 10));
    try std.testing.expectEqual(@as(usize, 17), ctrl.annotations.bookmark_count);
    // Tap card body on page 0 -> jumps to bookmark's page (p.1).
    try std.testing.expect(ctrl.handleTap(ann_lo.prev_pill.x + 10, ann_lo.prev_pill.y + 10));
    try std.testing.expect(ctrl.handleTap(ann_row0.x + 20, ann_row0.y + 20));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expectEqual(@as(u32, 1), ctrl.engine.current_page);

    // 7. Sync screen interactive buttons.
    ctrl.navigate(.sync);
    const sync_lo = layout_mod.SyncLayout.compute(1072, 1408, false);
    try std.testing.expect(ctrl.handleTap(sync_lo.lan_btn.x + 12, sync_lo.lan_btn.y + 12));
    try std.testing.expect(ctrl.sync.lan_drop.status == .listening);
    const sync_lo_on = layout_mod.SyncLayout.compute(1072, 1408, true);
    try std.testing.expect(ctrl.handleTap(sync_lo_on.kosync_btn.x + 12, sync_lo_on.kosync_btn.y + 12));
    try std.testing.expect(ctrl.kosync_sync_requested);
    try std.testing.expect(ctrl.handleTap(sync_lo_on.rescan_btn.x + 12, sync_lo_on.rescan_btn.y + 12));
    try std.testing.expect(ctrl.library_rescan_requested);
    try std.testing.expect(ctrl.handleTap(sync_lo_on.opds_refresh_btn.x + 12, sync_lo_on.opds_refresh_btn.y + 12));
    try std.testing.expect(ctrl.opds_refresh_requested);

    // 8. KOSync Conflict Cancel button & hardware Back do NOT overwrite local page.
    ctrl.sync.kosync.policy = .ask_user;
    _ = ctrl.applyRemoteKosync(ProgressSnapshot.make(500, "hash500", 88, 880, 5000, "phone"));
    try std.testing.expectEqual(Screen.kosync_conflict, ctrl.screen);
    const cf = layout_mod.ConflictLayout.compute(1072, 1408);
    try std.testing.expect(ctrl.handleTap(cf.cancel_pill.x + 12, cf.cancel_pill.y + 12));
    try std.testing.expectEqual(Screen.reading, ctrl.screen);
    try std.testing.expect(!ctrl.sync.kosync.pending_conflict.active);
    try std.testing.expectEqual(@as(u32, 1), ctrl.engine.current_page);

    // 9. Visible Zoom [-] / 100% / [+] control bar in Reading screen.
    ctrl.engine.zoom.setScale(150, 1072, 1408);
    try std.testing.expect(ctrl.showZoomControls());
    const rd_lo = layout_mod.ReadingLayout.computeForSettings(1072, 1408, ctrl.settings, false);
    try std.testing.expect(ctrl.handleTap(rd_lo.zoom_in_pill.x + 10, rd_lo.zoom_in_pill.y + 10));
    try std.testing.expectEqual(@as(u16, 175), ctrl.engine.zoom.scale_pct);
    try std.testing.expect(ctrl.handleTap(rd_lo.zoom_out_pill.x + 10, rd_lo.zoom_out_pill.y + 10));
    try std.testing.expectEqual(@as(u16, 150), ctrl.engine.zoom.scale_pct);
    try std.testing.expect(ctrl.handleTap(rd_lo.zoom_reset_pill.x + 10, rd_lo.zoom_reset_pill.y + 10));
    try std.testing.expectEqual(@as(u16, 100), ctrl.engine.zoom.scale_pct);
}
