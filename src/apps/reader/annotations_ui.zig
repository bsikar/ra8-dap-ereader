//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Annotations drawer filter/export/edit state machine (`RA8FW-2408`).
//! Supports filtering by scope (`This Book` / `All Books`), kind
//! (`All` / `Bookmarks` / `Highlights` / `Notes`), optional highlight color,
//! editing highlight notes via VirtualKeyboard, and triggering Markdown/JSON
//! note exports to `/NOTES/<slug>.md|.json`. Zero heap.

const std = @import("std");
const annotations_mod = @import("annotations.zig");
const export_mod = @import("export_notes.zig");

pub const max_filtered_items: usize = annotations_mod.max_bookmarks + annotations_mod.max_highlights;

pub const AnnotScope = enum(u8) {
    this_book = 0,
    all_books = 1,

    pub fn label(self: AnnotScope) []const u8 {
        return switch (self) {
            .this_book => "This Book",
            .all_books => "All Books",
        };
    }

    pub fn toggle(self: AnnotScope) AnnotScope {
        return if (self == .this_book) .all_books else .this_book;
    }
};

pub const AnnotKindFilter = enum(u8) {
    all = 0,
    bookmarks = 1,
    highlights = 2,
    notes = 3,

    pub fn label(self: AnnotKindFilter) []const u8 {
        return switch (self) {
            .all => "All",
            .bookmarks => "BM",
            .highlights => "HL",
            .notes => "Notes",
        };
    }
};

pub const NoteExportRequest = enum(u8) {
    none = 0,
    markdown_book = 1,
    json_book = 2,
    markdown_all = 3,
};

pub const FilteredItemKind = enum(u8) {
    bookmark = 0,
    highlight = 1,
};

pub const FilteredAnnotItem = struct {
    kind: FilteredItemKind = .bookmark,
    index: usize = 0,
};

pub const AnnotationsUiState = struct {
    scope: AnnotScope = .this_book,
    kind_filter: AnnotKindFilter = .all,
    color_filter: ?annotations_mod.HighlightColor = null,
    edit_highlight_id: ?u32 = null,
    edit_note_submitted: bool = false,
    edit_note_cancelled: bool = false,
    pending_export: NoteExportRequest = .none,

    pub fn cycleColorFilter(self: *AnnotationsUiState) void {
        self.color_filter = if (self.color_filter) |c| switch (c) {
            .yellow => .green,
            .green => .blue,
            .blue => .pink,
            .pink => .orange,
            .orange => .underline,
            .underline => null,
        } else .yellow;
    }

    pub fn colorFilterLabel(self: AnnotationsUiState) []const u8 {
        return if (self.color_filter) |c| switch (c) {
            .yellow => "Yel",
            .green => "Grn",
            .blue => "Blu",
            .pink => "Pnk",
            .orange => "Org",
            .underline => "Und",
        } else "Color";
    }
};

/// Collects matching bookmarks and highlights honoring scope, kind, and color filters.
pub fn collectFilteredItems(
    mgr: *const annotations_mod.AnnotationManager,
    ui: AnnotationsUiState,
    active_book_id: ?u32,
    out: []FilteredAnnotItem,
) usize {
    const filter_book: ?u32 = if (ui.scope == .this_book) active_book_id else null;
    var n: usize = 0;

    if (ui.kind_filter == .all or ui.kind_filter == .bookmarks) {
        if (ui.color_filter == null) {
            for (0..mgr.bookmark_count) |i| {
                if (n >= out.len) break;
                const bm = &mgr.bookmarks[i];
                if (filter_book) |bid| {
                    if (bm.book_id != bid) continue;
                }
                out[n] = .{ .kind = .bookmark, .index = i };
                n += 1;
            }
        }
    }

    if (ui.kind_filter == .all or ui.kind_filter == .highlights or ui.kind_filter == .notes) {
        for (0..mgr.highlight_count) |i| {
            if (n >= out.len) break;
            const hl = &mgr.highlights[i];
            if (filter_book) |bid| {
                if (hl.locator.book_id != bid) continue;
            }
            if (ui.kind_filter == .notes and hl.note_len == 0) continue;
            if (ui.color_filter) |cf| {
                if (hl.color != cf) continue;
            }
            out[n] = .{ .kind = .highlight, .index = i };
            n += 1;
        }
    }
    return n;
}

/// Executes a pending Markdown/JSON export request from the Annotations drawer
/// and sets a visible status toast with the exported path or error.
pub noinline fn executePendingExport(app: anytype, req: NoteExportRequest) bool {
    if (req == .none) return false;
    var path_buf: [96]u8 = undefined;
    var stack_buf: [8192]u8 = undefined;
    const out_buf: []u8 = &stack_buf;

    const active_id: u32 = if (app.ctrl.engine.book_open)
        app.ctrl.engine.book_id
    else if (app.ctrl.shelf.book_count > 0)
        app.ctrl.shelf.books[0].id
    else
        0;
    const title: []const u8 = if (active_id != 0)
        (if (app.ctrl.shelf.findBook(active_id)) |b| b.title() else "book")
    else
        "all_notes";

    const payload: []const u8 = switch (req) {
        .none => return false,
        .markdown_book => export_mod.exportMarkdown(&app.ctrl.annotations, active_id, title, out_buf) catch {
            app.ctrl.setStatusNotice("Export failed: notes too large for buffer");
            app.ctrl.markDirty(.du_fast);
            return false;
        },
        .json_book => export_mod.exportJson(&app.ctrl.annotations, active_id, out_buf) catch {
            app.ctrl.setStatusNotice("Export failed: JSON too large for buffer");
            app.ctrl.markDirty(.du_fast);
            return false;
        },
        .markdown_all => export_mod.exportAllMarkdown(&app.ctrl.annotations, out_buf) catch {
            app.ctrl.setStatusNotice("Export failed: notes too large for buffer");
            app.ctrl.markDirty(.du_fast);
            return false;
        },
    };

    const path: []const u8 = switch (req) {
        .none => unreachable,
        .markdown_book => export_mod.buildExportPath(title, "md", &path_buf),
        .json_book => export_mod.buildExportPath(title, "json", &path_buf),
        .markdown_all => export_mod.buildExportPath("all_notes", "md", &path_buf),
    };

    if (app.note_export_hook) |hook| {
        hook.write_file_fn(hook.ctx, path, payload) catch {
            app.ctrl.setStatusNotice("SD write failed while exporting notes");
            app.ctrl.markDirty(.du_fast);
            return false;
        };
        var msg_buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "Exported {s}", .{path}) catch "Notes exported";
        app.ctrl.setStatusNotice(msg);
        app.ctrl.markDirty(.du_fast);
        return true;
    }

    var msg_buf: [64]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "Ready ({d}B) - attach SD to save", .{payload.len}) catch "Export ready (no SD)";
    app.ctrl.setStatusNotice(msg);
    app.ctrl.markDirty(.du_fast);
    return true;
}

test "annotations_ui filters by book scope, kind (BM/HL/Notes), and highlight color" {
    var mgr = annotations_mod.AnnotationManager.init();
    _ = try mgr.addBookmark(1, 0, 2, "B1 Ch1", 10);
    _ = try mgr.addBookmark(2, 0, 4, "B2 Ch1", 20);
    _ = try mgr.addHighlight(.{ .book_id = 1, .chapter_index = 0, .page_index = 2 }, .yellow, "Quote A", "", 30);
    _ = try mgr.addHighlight(.{ .book_id = 1, .chapter_index = 1, .page_index = 5 }, .blue, "Quote B", "Important note", 40);
    _ = try mgr.addHighlight(.{ .book_id = 2, .chapter_index = 0, .page_index = 1 }, .blue, "Quote C", "Other book", 50);

    var items: [16]FilteredAnnotItem = undefined;

    // This Book (book 1), All -> 1 BM + 2 HL = 3.
    var ui = AnnotationsUiState{ .scope = .this_book, .kind_filter = .all };
    try std.testing.expectEqual(@as(usize, 3), collectFilteredItems(&mgr, ui, 1, &items));

    // All Books, All -> 2 BM + 3 HL = 5.
    ui.scope = .all_books;
    try std.testing.expectEqual(@as(usize, 5), collectFilteredItems(&mgr, ui, 1, &items));

    // This Book, Notes only -> 1 highlight with note_len > 0.
    ui.scope = .this_book;
    ui.kind_filter = .notes;
    try std.testing.expectEqual(@as(usize, 1), collectFilteredItems(&mgr, ui, 1, &items));
    try std.testing.expectEqual(FilteredItemKind.highlight, items[0].kind);

    // All Books, Blue filter -> 2 blue highlights (bookmarks excluded when color filter set).
    ui.scope = .all_books;
    ui.kind_filter = .all;
    ui.color_filter = .blue;
    try std.testing.expectEqual(@as(usize, 2), collectFilteredItems(&mgr, ui, 1, &items));
}
