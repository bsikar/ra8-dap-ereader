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

pub const MAX_SAVED_POSITIONS: usize = library_mod.MAX_BOOKS;
pub const MAX_PAGE_TEXT_LINES: usize = 42;
pub const MAX_PAGE_LINE_BYTES: usize = 128;

pub const PageTextLine = struct {
    buf: [MAX_PAGE_LINE_BYTES]u8 = @splat(0),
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

    saved_positions: [MAX_SAVED_POSITIONS]SavedPosition = @splat(.{}),
    saved_position_count: usize = 0,

    page_lines: [MAX_PAGE_TEXT_LINES]PageTextLine = @splat(.{}),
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

    pub fn init() ReaderController {
        return .{};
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
        if (self.page_line_count >= MAX_PAGE_TEXT_LINES) return;
        var slot = PageTextLine{
            .is_paragraph_end = is_paragraph_end,
            .is_heading = is_heading,
            .is_indented = is_indented,
        };
        const n = ui_gfx.utf8SafeLen(line[0..@min(line.len, MAX_PAGE_LINE_BYTES)]);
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
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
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
                // Top HUD toolbar hit-tested strictly via ReadingLayout.hud_slots.
                if (self.engine.hud_visible) {
                    if (lo.hud_bar.contains(x, y)) {
                        for (lo.hud_slots, 0..) |slot_r, slot| {
                            if (!slot_r.contains(x, y)) continue;
                            switch (slot) {
                                0 => self.closeCurrentBook(),
                                1 => {
                                    self.engine.hud_visible = false;
                                    self.navigate(.toc);
                                },
                                2 => {
                                    self.engine.hud_visible = false;
                                    self.navigate(.annotations);
                                },
                                3 => {
                                    _ = self.toggleTranslateOverlay();
                                },
                                4 => {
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
                if (self.engine.book_open and self.settings.tap_zone_layout == settings_mod.TapZoneLayout.one_hand_left) {
                    return self.handleOneHandLeftTap(x, y);
                }
                const action = self.engine.handleTap(x, y, self.settings);
                self.afterReaderAction(action);
                return action != .none;
            },
            .library => return self.handleLibraryTap(x, y),
            .toc => {
                const lo = layout_mod.TocLayout.compute(w, h, self.engine.rtl_active);
                if (!lo.drawer.contains(x, y)) {
                    self.screen = if (self.engine.book_open) .reading else .library;
                    self.markDirty(.gc16_full);
                    return true;
                }
                if (lo.header.contains(x, y) or y < layout_mod.TocLayout.ROW_TOP) return true;
                for (0..self.engine.toc_count) |row| {
                    const row_r = lo.rowRect(row) orelse break;
                    if (row_r.contains(x, y)) {
                        _ = self.engine.jumpToToc(row) catch return false;
                        self.screen = .reading;
                        self.afterReaderAction(.page_changed);
                        return true;
                    }
                }
                return false;
            },
            .settings => return self.handleSettingsTap(x, y),
            .annotations, .sync => {
                const lo = layout_mod.DrawerHeaderLayout.compute(w, h);
                if (lo.back_pill.contains(x, y)) {
                    self.screen = if (self.engine.book_open) .reading else .library;
                    self.markDirty(.gc16_full);
                    return true;
                }
                return false;
            },
            .kosync_conflict => {
                const lo = layout_mod.ConflictLayout.compute(w, h);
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
        if (self.screen != .reading) return false;
        const action = self.engine.handleDoubleTap(x, y);
        self.afterReaderAction(action);
        return action != .none;
    }

    pub fn handleSwipe(self: *ReaderController, dir: SwipeDirection) bool {
        if (self.screen != .reading) return false;
        const action = self.engine.handleSwipe(dir, self.settings);
        self.afterReaderAction(action);
        return action != .none;
    }

    pub fn handlePinch(self: *ReaderController, scale_permille: u16) bool {
        if (self.screen != .reading or !self.engine.book_open) return false;
        const target_pct: u16 = @intCast(std.math.clamp(
            (@as(u32, self.engine.zoom.scale_pct) * @as(u32, @max(scale_permille, 100))) / 1000,
            reader_mod.MIN_ZOOM_PCT,
            reader_mod.MAX_ZOOM_PCT,
        ));
        self.engine.zoom.setScale(target_pct, self.engine.viewport_w, self.engine.viewport_h);
        self.markDirty(.du_fast);
        return true;
    }

    pub fn handleButton(self: *ReaderController, btn: HardwareButton) bool {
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
            .toc, .annotations, .sync, .settings => {
                if (btn == .back) {
                    self.screen = if (self.engine.book_open) .reading else .library;
                    self.markDirty(.gc16_full);
                    return true;
                }
                return false;
            },
            .kosync_conflict => {
                if (btn == .back) {
                    _ = self.resolveKosyncConflict(.keep_local) catch {};
                    return true;
                }
                return false;
            },
            .library => {
                if (btn == .back and self.book_sheet.visible) {
                    self.closeBookActionSheet();
                    return true;
                }
                if (btn == .page_next) {
                    const lo = layout_mod.LibraryLayout.computeForShelf(@max(self.engine.viewport_w, 1), @max(self.engine.viewport_h, 1), self.shelf.shouldShowFilterBar());
                    var idxs: [library_mod.MAX_BOOKS]usize = undefined;
                    const visible = self.shelf.queryShelf("", &idxs);
                    const per_page: usize = @max(lo.shelfMetrics(&self.shelf).items_per_page, 1);
                    const total_pages: usize = @max((visible + per_page - 1) / per_page, 1);
                    if (self.shelf.page_index + 1 < total_pages) {
                        self.shelf.page_index += 1;
                        self.markDirty(.du_fast);
                        return true;
                    }
                    return false;
                }
                if (btn == .page_prev and self.shelf.page_index > 0) {
                    self.shelf.page_index -= 1;
                    self.markDirty(.du_fast);
                    return true;
                }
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
        const local_pos = self.findSavedPosition(remote.book_id) orelse SavedPosition{
            .book_id = remote.book_id,
        };
        const local = ProgressSnapshot.make(
            remote.book_id,
            remote.docHash(),
            local_pos.page_index,
            local_pos.progress_permille,
            local_pos.timestamp_s,
            "ereader",
        );
        const res = self.sync.kosync.reconcile(local, remote);
        switch (res.action) {
            .pull_remote => self.applyWinningSnapshot(res.winner),
            .conflict_pending => {
                self.screen = .kosync_conflict;
                self.markDirty(.gc16_full);
            },
            .in_sync, .push_local => {},
        }
        return res.action;
    }

    pub fn resolveKosyncConflict(self: *ReaderController, choice: UserConflictChoice) ControllerError!SyncAction {
        const res = self.sync.kosync.resolvePendingConflict(choice) catch return error.NoPendingConflict;
        if (res.action == .pull_remote) {
            self.applyWinningSnapshot(res.winner);
        }
        self.screen = if (self.engine.book_open) .reading else .library;
        self.markDirty(.gc16_full);
        return res.action;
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
        for (self.saved_positions[0..self.saved_position_count]) |pos| {
            if (pos.book_id == book_id) return pos;
        }
        return null;
    }

    pub fn recordSavedPosition(self: *ReaderController, pos: SavedPosition) void {
        self.persistPosition(pos);
    }

    pub fn hitTestLibraryBook(self: *const ReaderController, x: u16, y: u16) ?u32 {
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
        const lo = layout_mod.LibraryLayout.computeForShelf(w, h, self.shelf.shouldShowFilterBar());
        if (!lo.content.contains(x, y) or self.shelf.book_count == 0) return null;
        var indices: [library_mod.MAX_BOOKS]usize = undefined;
        const visible = self.shelf.queryShelf("", &indices);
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

    fn afterReaderAction(self: *ReaderController, action: ReaderAction) void {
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
        self.book_sheet = .{ .visible = true, .book_id = book_id, .showing_info = false };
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
        for (0..self.saved_position_count) |i| {
            if (self.saved_positions[i].book_id != book_id) continue;
            std.mem.copyForwards(SavedPosition, self.saved_positions[i .. self.saved_position_count - 1], self.saved_positions[i + 1 .. self.saved_position_count]);
            self.saved_position_count -= 1;
            break;
        }
        self.setStatusNotice("Book removed from library");
        self.settings_dirty = true;
        self.markDirty(.gc16_full);
    }

    fn handleOneHandLeftTap(self: *ReaderController, x: u16, y: u16) bool {
        const w: u32 = @max(self.engine.viewport_w, 1);
        const h: u32 = @max(self.engine.viewport_h, 1);
        const x_pct: u32 = (@as(u32, x) * 100) / w;
        if (@as(u32, y) * 10 < h or x_pct >= 75) {
            self.engine.hud_visible = !self.engine.hud_visible;
            self.engine.last_refresh_hint = if (self.engine.hud_visible) .du_fast else .gc16_full;
            self.afterReaderAction(.hud_toggled);
            return true;
        }
        if (self.engine.hud_visible) self.engine.hud_visible = false;
        const thumb_next = (x_pct < 45);
        const go_next = if (self.engine.rtl_active) !thumb_next else thumb_next;
        const step: i32 = @intCast(@max((h * 3) / 4, 1));
        const action: ReaderAction = if (self.engine.mode == .longstrip)
            self.engine.scrollVertical(if (thumb_next) step else -step, self.settings)
        else if (go_next) self.engine.nextPage(self.settings) else self.engine.prevPage(self.settings);
        self.afterReaderAction(action);
        return action != .none;
    }

    fn handleBookSheetTap(self: *ReaderController, w: u16, h: u16, x: u16, y: u16) bool {
        const slo = layout_mod.BookActionSheetLayout.compute(w, h, self.book_sheet.showing_info);
        if (!slo.sheet.contains(x, y)) {
            self.closeBookActionSheet();
            return true;
        }
        if (self.book_sheet.showing_info) {
            if (slo.close_pill.contains(x, y)) self.closeBookActionSheet();
            return true;
        }
        const bid = self.book_sheet.book_id;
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
                    self.deleteBookFromLibrary(bid);
                    self.closeBookActionSheet();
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
            var tab_x: u16 = (if (!lo.cbz_tab.isEmpty()) lo.cbz_tab.right() else lo.all_tab.right()) +| 10;
            for (self.shelf.collections) |col| {
                if (!col.active) continue;
                const tab_r = lo.collectionTabRect(tab_x, col.name_len) orelse break;
                if (tab_r.contains(x, y)) {
                    self.shelf.setFilter(.{ .collection = col.id });
                    self.markDirty(.gc16_full);
                    return true;
                }
                tab_x = tab_r.right() +| 10;
            }
            return false;
        }

        // Book shelf cards hit-tested via LibraryLayout.
        const book_id = self.hitTestLibraryBook(x, y) orelse return false;
        self.openBookById(book_id) catch return false;
        return true;
    }

    pub fn handleSettingsSliderDrag(self: *ReaderController, x: u16, y: u16) bool {
        if (self.screen != .settings or self.settings_tab != .display) return false;
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
        const lo = layout_mod.SettingsLayout.compute(w, h);
        return self.handleFrontlightSliders(lo, x, y);
    }

    fn handleFrontlightSliders(self: *ReaderController, lo: layout_mod.SettingsLayout, x: u16, y: u16) bool {
        if (lo.bright_hit.contains(x, y) and lo.bright_hit.w > 0) {
            const pct: u8 = @intCast(@min((@as(u32, x - lo.bright_hit.x) * 100) / lo.bright_hit.w, 100));
            self.settings.frontlight.setCustom(pct, self.settings.frontlight.warmth_pct);
            self.frontlight_dirty = true;
            self.settings_dirty = true;
            self.markDirty(.du_fast);
            return true;
        }
        if (lo.warm_hit.contains(x, y) and lo.warm_hit.w > 0) {
            const pct: u8 = @intCast(@min((@as(u32, x - lo.warm_hit.x) * 100) / lo.warm_hit.w, 100));
            self.settings.frontlight.setCustom(self.settings.frontlight.brightness_pct, pct);
            self.frontlight_dirty = true;
            self.settings_dirty = true;
            self.markDirty(.du_fast);
            return true;
        }
        return false;
    }

    fn markFormattingChanged(self: *ReaderController) void {
        self.reflow_dirty = true;
        self.settings_dirty = true;
        self.markDirty(.gc16_full);
    }

    fn handleSettingsTap(self: *ReaderController, x: u16, y: u16) bool {
        const w = @max(self.engine.viewport_w, 1);
        const h = @max(self.engine.viewport_h, 1);
        const lo = layout_mod.SettingsLayout.compute(w, h);

        if (lo.header.contains(x, y)) {
            if (lo.back_pill.contains(x, y)) {
                self.screen = if (self.engine.book_open) .reading else .library;
                self.markDirty(.gc16_full);
                return true;
            }
            return false;
        }

        const tabs = [_]layout_mod.SettingsTab{ .typography, .layout, .display };
        if (hitPill(&lo.tab_pills, x, y)) |idx| {
            self.settings_tab = tabs[idx];
            self.markDirty(.gc16_full);
            return true;
        }

        switch (self.settings_tab) {
            .typography => {
                const fonts = [_]settings_mod.FontFamily{ .serif, .sans_serif, .monospace, .dyslexic, .cjk_mincho };
                if (hitPill(&lo.font_pills, x, y)) |idx| {
                    self.settings.font_family = fonts[idx];
                    self.markFormattingChanged();
                    return true;
                }
                const fdir: i8 = if (lo.font_size_row.dec_pill.contains(x, y)) -1 else if (lo.font_size_row.inc_pill.contains(x, y)) 1 else 0;
                if (fdir != 0) {
                    self.settings.stepFontSizePreset(fdir);
                    self.markFormattingChanged();
                    return true;
                }
                if (lo.bold_row.contains(x, y)) {
                    self.settings.font_bold = !self.settings.font_bold;
                    self.markFormattingChanged();
                    return true;
                }
            },
            .layout => {
                const margin_presets = [_]settings_mod.MarginPreset{ .narrow, .balanced, .wide };
                if (hitPill(&lo.margin_preset_pills, x, y)) |idx| {
                    self.settings.applyMarginPreset(margin_presets[idx]);
                    self.markFormattingChanged();
                    return true;
                }
                const step_rows = [_]layout_mod.StepperRow{ lo.margin_h_row, lo.margin_v_row, lo.line_space_row, lo.para_gap_row };
                for (step_rows, 0..) |sr, kind| {
                    const dir: i8 = if (sr.dec_pill.contains(x, y)) -1 else if (sr.inc_pill.contains(x, y)) 1 else 0;
                    if (dir == 0) continue;
                    switch (kind) {
                        0 => self.settings.stepMarginH(dir),
                        1 => self.settings.stepMarginV(dir),
                        2 => self.settings.stepLineSpacingPreset(dir),
                        else => self.settings.stepParaSpacing(dir),
                    }
                    self.markFormattingChanged();
                    return true;
                }
                const aligns = [_]settings_mod.TextAlignment{ .justified, .left };
                if (hitPill(&lo.align_pills, x, y)) |idx| {
                    self.settings.setTextAlign(aligns[idx]);
                    self.markFormattingChanged();
                    return true;
                }
            },
            .display => {
                if (hitPill(&lo.gc16_pills, x, y)) |idx| {
                    self.settings.setGc16CadencePreset(idx);
                    self.cadence_dirty = true;
                    self.settings_dirty = true;
                    self.markDirty(.gc16_full);
                    return true;
                }
                const fstyles = [_]settings_mod.FooterStyle{ .full, .compact, .hidden };
                if (hitPill(&lo.footer_pills, x, y)) |idx| {
                    self.settings.setFooterStyle(fstyles[idx]);
                    self.markFormattingChanged();
                    return true;
                }
                if (hitPill(&lo.status_bar_pills, x, y)) |idx| {
                    self.settings.show_status_bar = (idx == 0);
                    self.markFormattingChanged();
                    return true;
                }
                const zones = [_]settings_mod.TapZoneLayout{ .standard, .one_hand_left, .one_hand_right, .edges_only };
                if (hitPill(&lo.tap_zone_pills, x, y)) |idx| {
                    self.settings.tap_zone_layout = zones[idx];
                    self.settings_dirty = true;
                    self.markDirty(.gc16_full);
                    return true;
                }
                if (lo.rtl_row.contains(x, y)) {
                    self.settings.rtl_default = !self.settings.rtl_default;
                    if (self.engine.book_open and self.engine.mode != .longstrip) {
                        self.engine.setRtl(self.settings.rtl_default);
                    }
                    self.settings_dirty = true;
                    self.markDirty(.gc16_full);
                    return true;
                }
                if (self.handleFrontlightSliders(lo, x, y)) return true;
            },
        }
        return false;
    }

    fn persistPosition(self: *ReaderController, pos: SavedPosition) void {
        _ = self.shelf.updateProgress(pos.book_id, pos.page_index, self.engine.total_pages, pos.timestamp_s) catch {};
        var updated = false;
        for (self.saved_positions[0..self.saved_position_count]) |*slot| {
            if (slot.book_id == pos.book_id) {
                slot.* = pos;
                updated = true;
                break;
            }
        }
        if (!updated and self.saved_position_count < MAX_SAVED_POSITIONS) {
            self.saved_positions[self.saved_position_count] = pos;
            self.saved_position_count += 1;
        }

        var doc_hash_buf: [sync_mod.MAX_DOC_HASH_LEN]u8 = undefined;
        if (self.resolveBookDocHash(pos.book_id, &doc_hash_buf)) |doc_hash| {
            const snap = ProgressSnapshot.make(
                pos.book_id,
                doc_hash,
                pos.page_index,
                pos.progress_permille,
                pos.timestamp_s,
                "ereader",
            );
            self.sync.kosync.enqueueLocalProgress(snap) catch {};
        }
    }

    fn resolveBookDocHash(self: *const ReaderController, book_id: u32, out: *[sync_mod.MAX_DOC_HASH_LEN]u8) ?[]const u8 {
        const book = self.shelf.findBook(book_id) orelse return null;
        return library_mod.computeDocHashHex(book, out);
    }

    fn applyWinningSnapshot(self: *ReaderController, win: ProgressSnapshot) void {
        const total = if (self.shelf.findBook(win.book_id)) |b| b.total_pages else self.engine.total_pages;
        _ = self.shelf.updateProgress(win.book_id, win.page_index, total, win.timestamp_s) catch {};
        if (self.engine.book_open and self.engine.book_id == win.book_id) {
            _ = self.engine.jumpToPage(
                @min(win.page_index, self.engine.total_pages -| 1),
                false,
                self.settings,
            ) catch {};
        }
        const pos = SavedPosition{
            .book_id = win.book_id,
            .page_index = win.page_index,
            .progress_permille = win.progress_permille,
            .timestamp_s = win.timestamp_s,
        };
        var found = false;
        for (self.saved_positions[0..self.saved_position_count]) |*slot| {
            if (slot.book_id == pos.book_id) {
                slot.* = pos;
                found = true;
                break;
            }
        }
        if (!found and self.saved_position_count < MAX_SAVED_POSITIONS) {
            self.saved_positions[self.saved_position_count] = pos;
            self.saved_position_count += 1;
        }
        self.markDirty(.gc16_full);
    }

    fn markDirty(self: *ReaderController, hint: RefreshHint) void {
        self.needs_redraw = true;
        if (@backingInt(hint) > @backingInt(self.pending_refresh)) {
            self.pending_refresh = hint;
        }
    }
};

fn hitPill(rects: []const layout_mod.Rect, x: u16, y: u16) ?usize {
    for (rects, 0..) |r, idx| {
        if (r.contains(x, y)) return idx;
    }
    return null;
}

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

    // 3. Re-open -> tap Delete -> removes book from shelf.
    try std.testing.expect(ctrl.handleLibraryLongPress(120, 220));
    try std.testing.expect(ctrl.handleTap(slo.action_pills[3].x + 20, slo.action_pills[3].y + 10));
    try std.testing.expect(!ctrl.book_sheet.visible);
    try std.testing.expectEqual(@as(usize, 1), ctrl.shelf.book_count);
    try std.testing.expect(ctrl.shelf.findBook(target_id) == null);
}
