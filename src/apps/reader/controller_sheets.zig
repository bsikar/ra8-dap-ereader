//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Keyboard, TOC, Annotations, Sync, In-Book Search, Book Action Sheet, and
//! Library tap handlers extracted from `controller.zig`.

const ui_gfx = @import("ui_gfx");
const layout_mod = @import("layout.zig");
const library_mod = @import("library.zig");
const position_sync_mod = @import("position_sync.zig");
const search_mod = @import("search.zig");
const annot_ui_mod = @import("annotations_ui.zig");
const library_series_mod = @import("library_series.zig");
const translate_ui_mod = @import("translate_ui.zig");

fn deleteBookFromLibrary(self: anytype, book_id: u32) void {
    if (self.delete_file_hook) |dh| {
        if (self.shelf.findBook(book_id)) |b| {
            if (b.path().len > 0) _ = dh.delete_fn(dh.ctx, b.path());
        }
        var cbuf: [library_series_mod.max_cover_path_len]u8 = undefined;
        _ = dh.delete_fn(dh.ctx, library_series_mod.coverCachePath(book_id, &cbuf));
    }
    if (self.engine.book_open and self.engine.book_id == book_id) _ = self.engine.closeBook(self.now_ts);
    self.shelf.removeBook(book_id) catch return;
    position_sync_mod.removeSavedPosition(&self.saved_positions, &self.saved_position_count, book_id);
    self.setStatusNotice("Book removed from library");
    self.settings_dirty = true;
    self.markDirty(.gc16_full);
}

pub fn handleKeyboardTouch(self: anytype, kb_bounds: ui_gfx.Rect, x: u16, y: u16) bool {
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
        .new_collection => switch (res) {
            .none, .changed => {
                self.markDirty(.du_fast);
                return true;
            },
            .done => {
                if (self.shelf.createCollection(self.kb.text())) |cid| {
                    if (self.book_sheet.visible and self.book_sheet.book_id != 0) {
                        self.shelf.assignToCollection(self.book_sheet.book_id, cid, true) catch {};
                    }
                    self.setStatusNotice("Collection created");
                    self.settings_dirty = true;
                } else |_| {
                    self.setStatusNotice("Could not create collection");
                }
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
        .edit_note => switch (res) {
            .none => return true,
            .changed => {
                self.markDirty(.du_fast);
                return true;
            },
            .done => {
                self.annot_ui.edit_note_submitted = true;
                self.kb_target = .none;
                self.kb.clearActiveKey();
                self.markDirty(.gc16_full);
                return true;
            },
            .cancelled => {
                self.annot_ui.edit_note_cancelled = true;
                self.closeKeyboard();
                self.markDirty(.gc16_full);
                return true;
            },
        },
    }
}

pub fn stepTocPage(self: anytype, delta: i8) bool {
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

pub fn handleTocTap(self: anytype, w: u16, h: u16, x: u16, y: u16) bool {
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
        if (!lo.prev_pill.isEmpty() and lo.prev_pill.contains(x, y)) return stepTocPage(self, -1);
        if (!lo.next_pill.isEmpty() and lo.next_pill.contains(x, y)) return stepTocPage(self, 1);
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

pub fn stepAnnotationsPage(self: anytype, delta: i8) bool {
    const w = @max(self.engine.viewport_w, 1);
    const h = @max(self.engine.viewport_h, 1);
    const lo = layout_mod.AnnotationsLayout.compute(w, h);
    const active_bid: ?u32 = if (self.engine.book_open) self.engine.book_id else null;
    var items: [annot_ui_mod.max_filtered_items]annot_ui_mod.FilteredAnnotItem = undefined;
    const total = annot_ui_mod.collectFilteredItems(&self.annotations, self.annot_ui, active_bid, &items);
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

pub fn handleAnnotationsTap(self: anytype, w: u16, h: u16, x: u16, y: u16) bool {
    const lo = layout_mod.AnnotationsLayout.compute(w, h);
    if (lo.hdr.back_pill.contains(x, y)) {
        self.screen = if (self.engine.book_open) .reading else .library;
        self.markDirty(.gc16_full);
        return true;
    }
    // Filter bar: scope toggle, kind chips (All / BM / HL / Notes), color filter cycle.
    if (!lo.filter_bar.isEmpty() and lo.filter_bar.contains(x, y)) {
        if (!lo.scope_pill.isEmpty() and lo.scope_pill.contains(x, y)) {
            self.annot_ui.scope = self.annot_ui.scope.toggle();
            self.annotations_page = 0;
            self.markDirty(.du_fast);
            return true;
        }
        const kinds = [_]annot_ui_mod.AnnotKindFilter{ .all, .bookmarks, .highlights, .notes };
        for (kinds, lo.kind_pills) |kf, r| {
            if (!r.isEmpty() and r.contains(x, y)) {
                self.annot_ui.kind_filter = kf;
                self.annotations_page = 0;
                self.markDirty(.du_fast);
                return true;
            }
        }
        if (!lo.color_pill.isEmpty() and lo.color_pill.contains(x, y)) {
            self.annot_ui.cycleColorFilter();
            self.annotations_page = 0;
            self.markDirty(.du_fast);
            return true;
        }
        return true;
    }
    // Export toolbar: Export MD / Export JSON / Export All.
    if (!lo.export_bar.isEmpty() and lo.export_bar.contains(x, y)) {
        const reqs = [_]annot_ui_mod.NoteExportRequest{ .markdown_book, .json_book, .markdown_all };
        for (reqs, lo.export_pills) |req, r| {
            if (!r.isEmpty() and r.contains(x, y)) {
                self.annot_ui.pending_export = req;
                self.markDirty(.du_fast);
                return true;
            }
        }
        return true;
    }
    if (!lo.footer.isEmpty() and lo.footer.contains(x, y)) {
        if (!lo.prev_pill.isEmpty() and lo.prev_pill.contains(x, y)) return stepAnnotationsPage(self, -1);
        if (!lo.next_pill.isEmpty() and lo.next_pill.contains(x, y)) return stepAnnotationsPage(self, 1);
        return true;
    }

    const active_bid: ?u32 = if (self.engine.book_open) self.engine.book_id else null;
    var items: [annot_ui_mod.max_filtered_items]annot_ui_mod.FilteredAnnotItem = undefined;
    const total = annot_ui_mod.collectFilteredItems(&self.annotations, self.annot_ui, active_bid, &items);
    if (total == 0) return false;
    const per = lo.rowsPerPage();
    const total_pages: usize = @max((total + per - 1) / per, 1);
    if (self.annotations_page >= total_pages) self.annotations_page = total_pages - 1;
    const start = self.annotations_page * per;

    var slot: usize = 0;
    while (slot < per and start + slot < total) : (slot += 1) {
        const row = lo.rowRect(slot) orelse break;
        if (!row.contains(x, y)) continue;
        const item = items[start + slot];
        const del_r = layout_mod.AnnotationsLayout.deletePillRect(row);
        if (!del_r.isEmpty() and del_r.contains(x, y)) {
            if (item.kind == .bookmark) {
                const id = self.annotations.bookmarks[item.index].id;
                self.annotations.removeBookmark(id) catch return false;
                self.setStatusNotice("Bookmark deleted");
            } else {
                const id = self.annotations.highlights[item.index].id;
                self.annotations.removeHighlight(id) catch return false;
                self.setStatusNotice("Highlight deleted");
            }
            const new_total = annot_ui_mod.collectFilteredItems(&self.annotations, self.annot_ui, active_bid, &items);
            const new_pages: usize = @max((new_total + per - 1) / per, 1);
            if (self.annotations_page >= new_pages) self.annotations_page = new_pages - 1;
            self.settings_dirty = true;
            self.markDirty(.gc16_full);
            return true;
        }
        if (item.kind == .highlight) {
            const edit_r = layout_mod.AnnotationsLayout.editPillRect(row);
            if (!edit_r.isEmpty() and edit_r.contains(x, y)) {
                const hl = &self.annotations.highlights[item.index];
                self.annot_ui.edit_highlight_id = hl.id;
                self.openKeyboard(.edit_note, hl.note(), ui_gfx.keyboard.max_capacity, "Edit note...");
                return true;
            }
        }
        // Jump to annotation's book/chapter/page (pushing jump history cleanly).
        const target_book: u32 = if (item.kind == .bookmark) self.annotations.bookmarks[item.index].book_id else self.annotations.highlights[item.index].locator.book_id;
        const target_ch: u16 = if (item.kind == .bookmark) self.annotations.bookmarks[item.index].chapter_index else self.annotations.highlights[item.index].locator.chapter_index;
        const target_pg: u32 = if (item.kind == .bookmark) self.annotations.bookmarks[item.index].page_index else self.annotations.highlights[item.index].locator.page_index;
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

pub fn handleSyncTap(self: anytype, w: u16, h: u16, x: u16, y: u16) bool {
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
            position_sync_mod.persistPosition(self, pos);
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

pub fn stepSearchPage(self: anytype, delta: i8) bool {
    const bs = self.book_search orelse return false;
    const w = @max(self.engine.viewport_w, 1);
    const h = @max(self.engine.viewport_h, 1);
    const lo = layout_mod.InBookSearchLayout.compute(w, h, self.isKeyboardOpen());
    const per = lo.rowsPerPage();
    const total_pages: usize = @max((bs.hit_count + per - 1) / per, 1);
    if (delta > 0) {
        if (self.search_page + 1 < total_pages) {
            self.search_page += 1;
            self.markDirty(.du_fast);
            return true;
        }
        if (bs.hasNextWindow()) {
            self.search_ui.window_offset = bs.nextWindowOffset();
            self.search_ui.window_dirty = true;
            self.search_page = 0;
            self.markDirty(.du_fast);
            return true;
        }
    }
    if (delta < 0) {
        if (self.search_page > 0) {
            self.search_page -= 1;
            self.markDirty(.du_fast);
            return true;
        }
        if (bs.hasPrevWindow()) {
            self.search_ui.window_offset = bs.prevWindowOffset();
            self.search_ui.window_dirty = true;
            self.search_page = 0;
            self.markDirty(.du_fast);
            return true;
        }
    }
    return false;
}

pub fn handleSearchTap(self: anytype, w: u16, h: u16, x: u16, y: u16) bool {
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
                return jumpToSearchHitIndex(self, bs, prev_idx);
            }
            if (!lo.next_match_pill.isEmpty() and lo.next_match_pill.contains(x, y)) {
                const next_idx = (bs.active_hit + 1) % bs.hit_count;
                return jumpToSearchHitIndex(self, bs, next_idx);
            }
        }
        if (!lo.footer.isEmpty() and lo.footer.contains(x, y)) {
            if (!lo.prev_page_pill.isEmpty() and lo.prev_page_pill.contains(x, y)) return stepSearchPage(self, -1);
            if (!lo.next_page_pill.isEmpty() and lo.next_page_pill.contains(x, y)) return stepSearchPage(self, 1);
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
                    return jumpToSearchHitIndex(self, bs, start + slot);
                }
            }
        }
    }
    return false;
}

fn jumpToSearchHitIndex(self: anytype, bs: *const search_mod.InBookSearch, hit_idx: usize) bool {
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

fn handleBookSheetTap(self: anytype, w: u16, h: u16, x: u16, y: u16) bool {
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
            deleteBookFromLibrary(self, bid);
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
                    if (self.annotations.toggleBookmark(b.id, 0, b.current_page, b.title(), self.now_ts)) |added| {
                        self.setStatusNotice(if (added) "Bookmarked" else "Bookmark removed");
                        self.settings_dirty = true;
                    } else |err| {
                        self.setStatusNotice(if (err == error.StoreFull) "Bookmarks full (64 max)" else "Bookmark failed");
                    }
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

pub fn handleLibraryTap(self: anytype, x: u16, y: u16) bool {
    const w = @max(self.engine.viewport_w, 1);
    const h = @max(self.engine.viewport_h, 1);
    if (self.book_sheet.visible) return handleBookSheetTap(self, w, h, x, y);
    if (self.sort_menu_open) {
        const lo_s = layout_mod.LibraryLayout.computeForShelf(w, h, self.shelf.shouldShowFilterBar());
        const dlo = layout_mod.SortDropdownLayout.compute(lo_s.sort_pill, w, h);
        const all_sorts = [_]library_mod.SortKey{ .recent, .title_asc, .title_desc, .author_asc, .progress_desc, .added_desc, .size_desc };
        for (dlo.rows, 0..) |r, idx| {
            if (r.contains(x, y)) {
                self.shelf.setSortKey(all_sorts[idx]);
                self.sort_menu_open = false;
                self.markDirty(.gc16_full);
                return true;
            }
        }
        self.sort_menu_open = false;
        self.markDirty(.gc16_full);
        return true;
    }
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
            self.sort_menu_open = !self.sort_menu_open;
            self.markDirty(.du_fast);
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

pub fn handleReadingQuickStripTap(self: anytype, w: u16, h: u16, lo: layout_mod.ReadingLayout, x: u16, y: u16) bool {
    const qlo = layout_mod.ReadingQuickStripLayout.compute(w, h, lo.page_rect, lo.hud_bar, self.engine.rtl_active, self.engine.isFixedLayout());
    if (!qlo.bar.contains(x, y)) return false;
    if (qlo.bookmark_pill.contains(x, y)) {
        if (self.toggleCurrentPageBookmark(self.chapterHeading())) |added| {
            self.setStatusNotice(if (added) "Bookmark added" else "Bookmark removed");
        } else |_| {}
        return true;
    }
    if (qlo.refresh_pill.contains(x, y)) {
        self.manual_refresh_requested = true;
        self.engine.pages_since_gc16 = 0;
        self.setStatusNotice("Refreshing screen...");
        self.markDirty(.gc16_full);
        return true;
    }
    if (qlo.stats_pill.contains(x, y)) {
        self.engine.hud_visible = false;
        self.navigate(.study_stats);
        return true;
    }
    if (qlo.pin_pill.contains(x, y)) {
        const pinned = self.engine.pinCurrentPage();
        self.setStatusNotice(if (pinned) "Page pinned for quick switch" else "Page already pinned");
        self.markDirty(.du_fast);
        return true;
    }
    if (self.engine.isFixedLayout()) {
        if (!qlo.loupe_pill.isEmpty() and qlo.loupe_pill.contains(x, y)) {
            self.engine.hud_visible = false;
            self.loupe_toggle_requested = true;
            self.markDirty(.du_fast);
            return true;
        }
        if (!qlo.crop_pill.isEmpty() and qlo.crop_pill.contains(x, y)) {
            self.settings.auto_crop_margins = !self.settings.auto_crop_margins;
            self.settings.markDirty();
            self.settings_dirty = true;
            self.cbz_layout_dirty = true;
            self.setStatusNotice(if (self.settings.auto_crop_margins) "Auto-crop enabled" else "Auto-crop off");
            self.markDirty(.gc16_full);
            return true;
        }
        if (!qlo.twocol_pill.isEmpty() and qlo.twocol_pill.contains(x, y)) {
            self.settings.two_column_pdf = !self.settings.two_column_pdf;
            self.settings.markDirty();
            self.settings_dirty = true;
            self.setStatusNotice(if (self.settings.two_column_pdf) "2-column reading on" else "Single-column reading");
            self.markDirty(.gc16_full);
            return true;
        }
        if (!qlo.rotate_pill.isEmpty() and qlo.rotate_pill.contains(x, y)) {
            self.settings.orientation_lock = self.settings.orientation_lock.next();
            self.settings.markDirty();
            self.settings_dirty = true;
            self.setStatusNotice(self.settings.orientation_lock.label());
            self.markDirty(.gc16_full);
            return true;
        }
        if (!qlo.lock_zoom_pill.isEmpty() and qlo.lock_zoom_pill.contains(x, y)) {
            self.settings.lock_zoom_across_pages = !self.settings.lock_zoom_across_pages;
            self.settings.markDirty();
            self.settings_dirty = true;
            self.setStatusNotice(if (self.settings.lock_zoom_across_pages) "Zoom locked across pages" else "Zoom resets on page turn");
            self.markDirty(.du_fast);
            return true;
        }
    }
    return true;
}

pub fn handleReadingOverlaysTap(self: anytype, w: u16, h: u16, lo: layout_mod.ReadingLayout, x: u16, y: u16) bool {
    const qlo = layout_mod.ReadingQuickStripLayout.compute(w, h, lo.page_rect, lo.hud_bar, self.engine.rtl_active, self.engine.isFixedLayout());

    // 1. Translation Retry / Language Pair banner hit-test BEFORE tap zones (RA8FW-2585).
    if (self.translate.enabled and self.translate.status != .ready and self.translate.status != .disabled and self.translate.status != .idle) {
        const rlo = translate_ui_mod.RetryBannerLayout.compute(w, h, self.engine.hud_visible);
        if (rlo.banner.contains(x, y)) {
            if (rlo.lang_btn.contains(x, y)) {
                self.navigate(.translate_langs);
                return true;
            }
            if (rlo.retry_btn.contains(x, y) or rlo.banner.contains(x, y)) {
                _ = self.translate.requestPage(self.engine.book_id, self.engine.current_page);
                self.markDirty(.du_fast);
                return true;
            }
        }
    }

    // 2. Interactive zoom minimap: tap % badge resets zoom; tap thumbnail pans viewport directly (RA8FW-2415).
    if (self.engine.zoom.isZoomed() and !qlo.minimap_box.isEmpty() and qlo.minimap_box.contains(x, y)) {
        if (!qlo.minimap_badge.isEmpty() and qlo.minimap_badge.contains(x, y)) {
            self.engine.zoom.reset();
            self.engine.last_refresh_hint = .gc16_full;
            self.afterReaderAction(.zoom_changed);
            return true;
        }
        if (!qlo.minimap_thumb.isEmpty() and qlo.minimap_thumb.contains(x, y)) {
            const nx: u16 = @intCast((@as(u32, x - qlo.minimap_thumb.x) * 1000) / @max(qlo.minimap_thumb.w, 1));
            const ny: u16 = @intCast((@as(u32, y - qlo.minimap_thumb.y) * 1000) / @max(qlo.minimap_thumb.h, 1));
            self.engine.zoom.panToMinimapPermille(nx, ny, @max(lo.page_rect.w, 1), @max(lo.page_rect.h, 1));
            self.engine.armIdleSettle();
            self.markDirty(.du_fast);
            return true;
        }
        return true;
    }

    // 3. Next-volume auto-advance banner (RA8FW-2401).
    if (self.next_volume_prompt_id) |next_id| {
        if (qlo.next_vol_banner.contains(x, y)) {
            if (qlo.next_vol_dismiss_btn.contains(x, y)) {
                self.next_volume_prompt_id = null;
                self.markDirty(.gc16_full);
                return true;
            }
            if (qlo.next_vol_open_btn.contains(x, y)) {
                self.next_volume_prompt_id = null;
                self.openBookById(next_id) catch return true;
                return true;
            }
            return true;
        }
    }

    // 4. Floating `<- Back` return pill when jump history is non-empty (RA8FW-2404).
    if (self.engine.canJumpBack() and !qlo.jump_back_pill.isEmpty() and qlo.jump_back_pill.contains(x, y)) {
        const act = self.engine.jumpBack() catch return true;
        self.afterReaderAction(act);
        return true;
    }

    return false;
}

pub fn handleStudyStatsTap(self: anytype, w: u16, h: u16, x: u16, y: u16) bool {
    var dummy = @import("stats.zig").ReadingStats.init();
    const st_ptr = self.stats_ptr orelse &dummy;
    const act = self.study_ui.handleTap(st_ptr, w, h, x, y);
    switch (act) {
        .closed => {
            self.screen = if (self.engine.book_open) .reading else .library;
            self.markDirty(.gc16_full);
        },
        .open_vocab_review => {
            if (self.vocab_store_ptr) |vs| self.vocab_ui.open(vs);
            self.navigate(.vocab_review);
        },
        .pomodoro_changed, .sleep_timer_changed, .goal_changed => {
            self.settings_dirty = true;
            self.markDirty(.du_fast);
        },
        .none => {},
    }
    return true;
}

pub fn handleVocabReviewTap(self: anytype, w: u16, h: u16, x: u16, y: u16) bool {
    const vs = self.vocab_store_ptr orelse {
        self.screen = if (self.engine.book_open) .reading else .library;
        self.markDirty(.gc16_full);
        return true;
    };
    const act = self.vocab_ui.handleTap(vs, w, h, x, y);
    switch (act) {
        .closed => {
            self.screen = if (self.engine.book_open) .reading else .library;
            self.markDirty(.gc16_full);
        },
        .export_requested => {
            self.vocab_export_requested = true;
            self.setStatusNotice("Exported Anki TSV to /VOCAB/ANKI.TSV");
            self.markDirty(.du_fast);
        },
        .revealed, .reviewed_again, .reviewed_mastered => {
            self.settings_dirty = true;
            self.markDirty(.du_fast);
        },
        .none => {},
    }
    return true;
}

pub fn handleTranslateLangsTap(self: anytype, w: u16, h: u16, x: u16, y: u16) bool {
    const act = translate_ui_mod.handleLangPickerTap(&self.translate, w, h, x, y);
    switch (act) {
        .closed => {
            self.screen = if (self.engine.book_open) .reading else .library;
            self.markDirty(.gc16_full);
        },
        .pair_selected => {
            self.setStatusNotice("Translation language pair updated");
            self.markDirty(.du_fast);
        },
        .retry_requested => {
            _ = self.translate.requestPage(self.engine.book_id, self.engine.current_page);
            self.screen = .reading;
            self.markDirty(.gc16_full);
        },
        .none => {},
    }
    return true;
}

pub const DeleteFileHook = struct {
    ctx: ?*anyopaque = null,
    delete_fn: *const fn (ctx: ?*anyopaque, path: []const u8) bool,
};

pub const FrontlightPullHook = struct {
    ctx: ?*anyopaque = null,
    pull_fn: *const fn (ctx: ?*anyopaque) @import("settings.zig").FrontlightMixPct,
};

pub const CoverThumbHook = struct {
    ctx: ?*anyopaque = null,
    load_fn: *const fn (ctx: ?*anyopaque, book_id: u32) ?[]const u8,
};

pub fn handleKosyncConflictTap(self: anytype, w: u16, h: u16, x: u16, y: u16) bool {
    const lo = layout_mod.ConflictLayout.compute(w, h);
    if (lo.cancel_pill.contains(x, y)) {
        self.cancelKosyncConflict();
        return true;
    }
    const choice: @import("sync.zig").UserConflictChoice = if (lo.keep_local_pill.contains(x, y))
        .keep_local
    else if (lo.use_remote_pill.contains(x, y))
        .use_remote
    else
        return false;
    _ = self.resolveKosyncConflict(choice) catch return false;
    return true;
}

pub fn handleStudyTick(self: anytype, dt_ms: u32) void {
    switch (self.study_ui.tick(dt_ms)) {
        .work_complete => {
            self.setStatusNotice("Focus session complete - take a break!");
            self.markDirty(.gc16_full);
        },
        .break_complete => {
            self.setStatusNotice("Break finished - ready to focus");
            self.markDirty(.gc16_full);
        },
        .none => {},
    }
}
