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

fn deleteBookFromLibrary(self: anytype, book_id: u32) void {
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
