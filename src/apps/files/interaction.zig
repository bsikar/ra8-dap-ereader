//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zig zero-heap touch hit-testing for the File Explorer app,
//! driven strictly by single-source geometry from `src/apps/files/layout.zig`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const files_app = @import("app.zig");
const features = @import("features.zig");
const files_layout = @import("layout.zig");

pub const TouchKind = enum(u8) {
    tap,
    long_press,
    swipe_left,
    swipe_right,
};

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16 = 0,
    y: u16 = 0,
};

pub const HitResult = enum(u8) {
    none,
    header_back,
    header_search,
    header_new,
    header_sort,
    header_sort_dir,
    breadcrumb_segment,
    breadcrumb_refresh,
    breadcrumb_select,
    breadcrumb_up,
    quick_jump,
    filter_chip,
    search_bar_edit,
    search_scope_toggle,
    search_clear,
    clipboard_paste,
    clipboard_clear,
    row_activate,
    row_action_menu,
    bulk_row_toggle,
    bulk_prev,
    bulk_next,
    bulk_all,
    bulk_copy,
    bulk_cut,
    bulk_move,
    bulk_optimize,
    bulk_delete,
    bulk_done,
    footer_prev,
    footer_next,
    sheet_open,
    sheet_optimize,
    sheet_rename,
    sheet_move,
    sheet_copy,
    sheet_cut,
    sheet_delete,
    sheet_info,
    sheet_cancel,
    info_close,
    input_key,
    input_backspace,
    input_clear,
    input_confirm,
    input_cancel,
    move_target,
    move_prev,
    move_next,
    move_confirm,
    move_cancel,
    delete_recursive_toggle,
    delete_confirm,
    delete_cancel,
    optimize_keep_original_toggle,
    optimize_confirm,
    optimize_cancel,
    swipe_page,
    modal_backdrop_dismiss,
};

pub const TouchController = struct {
    pub fn handleTouch(
        app: *files_app.FilesApp,
        vw: u16,
        vh: u16,
        input: TouchInput,
    ) HitResult {
        if (vw == 0 or vh == 0) return .none;
        const lo = files_layout.Layout.computeForApp(vw, vh, &ui_gfx.Theme.epaper_light, app.clipboard.isActive());
        if (lo.visible_row_count > 0) {
            app.setRowsPerPage(lo.visible_row_count);
        }
        if (lo.move_visible_count > 0) {
            app.move_rows_per_page = lo.move_visible_count;
        }

        return switch (app.modal) {
            .action_sheet => handleActionSheet(app, &lo, input),
            .info_sheet => handleInfoSheet(app, &lo, input),
            .text_input => handleTextInput(app, &lo, input),
            .move_picker => handleMovePicker(app, &lo, input),
            .delete_confirm => handleDeleteConfirm(app, &lo, input),
            .optimize_confirm => handleOptimizeConfirm(app, &lo, input),
            .none => handleBrowse(app, &lo, input),
        };
    }

    fn handleBrowse(app: *files_app.FilesApp, lo: *const files_layout.Layout, input: TouchInput) HitResult {
        if (input.kind == .swipe_left) {
            app.handleAction(.next_page);
            return .swipe_page;
        }
        if (input.kind == .swipe_right) {
            app.handleAction(.prev_page);
            return .swipe_page;
        }
        if (input.kind != .tap and input.kind != .long_press) return .none;

        const px: i32 = input.x;
        const py: i32 = input.y;

        if (input.kind == .long_press and lo.header_sort_pill.contains(px, py)) {
            app.handleAction(.toggle_sort_dir);
            return .header_sort_dir;
        }

        if (input.kind == .tap) {
            if (lo.header_back_pill.contains(px, py)) {
                app.handleAction(.go_home);
                return .header_back;
            }
            if (lo.header_search_pill.contains(px, py)) {
                app.handleAction(.open_search);
                return .header_search;
            }
            if (lo.header_new_pill.contains(px, py)) {
                app.handleAction(.open_new_folder);
                return .header_new;
            }
            if (lo.header_sort_pill.contains(px, py)) {
                app.handleAction(.cycle_sort);
                return .header_sort;
            }
            if (lo.header_sort_dir_pill.contains(px, py)) {
                app.handleAction(.toggle_sort_dir);
                return .header_sort_dir;
            }
            if (lo.breadcrumb_select_pill.contains(px, py)) {
                if (app.bulk_mode) {
                    app.handleAction(.exit_bulk_mode);
                } else {
                    app.handleAction(.enter_bulk_mode);
                }
                return .breadcrumb_select;
            }
            if (app.bulk_mode) {
                if (lo.bulk_prev_btn.contains(px, py) and app.page_index > 0) {
                    app.handleAction(.prev_page);
                    return .bulk_prev;
                }
                if (lo.bulk_next_btn.contains(px, py) and app.page_index + 1 < app.pageCount()) {
                    app.handleAction(.next_page);
                    return .bulk_next;
                }
            } else {
                if (lo.breadcrumb_refresh_pill.contains(px, py)) {
                    app.handleAction(.refresh);
                    return .breadcrumb_refresh;
                }
                if (lo.breadcrumb_up_pill.contains(px, py)) {
                    if (!app.isAtRoot()) {
                        app.handleAction(.navigate_up);
                        return .breadcrumb_up;
                    }
                    return .none;
                }
                if (lo.breadcrumb_path.contains(px, py)) {
                    const bc_font = ui_gfx.Theme.epaper_light.font(if (lo.compact) .caption else .body);
                    var segs: [files_layout.max_breadcrumb_segs]files_layout.BreadcrumbSegment = undefined;
                    const seg_n = files_layout.computeBreadcrumbSegments(app.currentPath(), lo.breadcrumb_path, bc_font, &segs);
                    for (segs[0..seg_n]) |seg| {
                        if (!seg.is_ellipsis and seg.rect.contains(px, py)) {
                            var target_buf: [files_app.max_path_len]u8 = undefined;
                            const tgt = seg.targetPath(app.currentPath());
                            @memcpy(target_buf[0..tgt.len], tgt);
                            app.handleAction(.{ .navigate_to = target_buf[0..tgt.len] });
                            return .breadcrumb_segment;
                        }
                    }
                }
            }
            for (lo.quick_jump_chips, 0..) |chip, idx| {
                if (chip.contains(px, py)) {
                    app.handleAction(.{ .quick_jump = files_app.QuickJump.all[idx] });
                    return .quick_jump;
                }
            }
            if (app.isSearchBarVisible()) {
                if (lo.search_clear_pill.contains(px, py)) {
                    app.handleAction(.clear_search);
                    return .search_clear;
                }
                if (lo.search_scope_pill.contains(px, py)) {
                    app.handleAction(.toggle_search_recursive);
                    return .search_scope_toggle;
                }
                if (lo.search_input_pill.contains(px, py)) {
                    app.handleAction(.open_search);
                    return .search_bar_edit;
                }
            } else {
                for (lo.filter_chips, 0..) |chip, idx| {
                    if (chip.contains(px, py)) {
                        app.handleAction(.{ .set_type_filter = features.TypeFilter.all_filters[idx] });
                        return .filter_chip;
                    }
                }
            }
            if (app.clipboard.isActive() and !lo.clipboard_bar.isEmpty()) {
                if (lo.clipboard_paste_btn.contains(px, py)) {
                    app.handleAction(.clipboard_paste);
                    return .clipboard_paste;
                }
                if (lo.clipboard_clear_btn.contains(px, py)) {
                    app.handleAction(.clipboard_clear);
                    return .clipboard_clear;
                }
            }
            if (app.bulk_mode) {
                if (lo.bulk_all_btn.contains(px, py)) {
                    if (app.entry_count > 0 and app.selectedCount() == app.entry_count) {
                        app.handleAction(.bulk_clear_selection);
                    } else {
                        app.handleAction(.bulk_select_all);
                    }
                    return .bulk_all;
                }
                if (lo.bulk_copy_btn.contains(px, py)) {
                    app.handleAction(.bulk_copy);
                    return .bulk_copy;
                }
                if (lo.bulk_cut_btn.contains(px, py)) {
                    app.handleAction(.bulk_cut);
                    return .bulk_cut;
                }
                if (lo.bulk_move_btn.contains(px, py)) {
                    app.handleAction(.bulk_move);
                    return .bulk_move;
                }
                if (lo.bulk_opt_btn.contains(px, py)) {
                    app.handleAction(.bulk_optimize);
                    return .bulk_optimize;
                }
                if (lo.bulk_delete_btn.contains(px, py)) {
                    app.handleAction(.bulk_delete);
                    return .bulk_delete;
                }
                if (lo.bulk_done_btn.contains(px, py)) {
                    app.handleAction(.exit_bulk_mode);
                    return .bulk_done;
                }
            } else {
                if (lo.footer_prev_pill.contains(px, py) and app.page_index > 0) {
                    app.handleAction(.prev_page);
                    return .footer_prev;
                }
                if (lo.footer_next_pill.contains(px, py) and app.page_index + 1 < app.pageCount()) {
                    app.handleAction(.next_page);
                    return .footer_next;
                }
            }
        }

        const start_idx = app.pageStartIndex(app.rows_per_page);
        const vis_total = app.visibleCount();
        for (lo.rows[0..lo.visible_row_count], 0..) |row, i| {
            if (start_idx + i >= vis_total) break;
            if (app.bulk_mode) {
                if (row.card.contains(px, py)) {
                    app.handleAction(.{ .bulk_toggle_row = i });
                    return .bulk_row_toggle;
                }
                continue;
            }
            if (input.kind == .long_press) {
                if (row.card.contains(px, py)) {
                    app.handleAction(.{ .open_action_sheet = i });
                    return .row_action_menu;
                }
                continue;
            }
            if (row.action_btn.contains(px, py)) {
                app.handleAction(.{ .open_action_sheet = i });
                return .row_action_menu;
            }
            if (row.tap_body.contains(px, py)) {
                app.handleAction(.{ .activate_row = i });
                return .row_activate;
            }
        }
        return .none;
    }

    fn handleActionSheet(app: *files_app.FilesApp, lo: *const files_layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (app.isSelectedEntryOptimizable()) {
            if (lo.sheet_opt_btns[0].contains(px, py)) {
                app.handleAction(.action_sheet_open);
                return .sheet_open;
            }
            if (lo.sheet_opt_btns[6].contains(px, py)) {
                app.handleAction(.action_sheet_optimize);
                return .sheet_optimize;
            }
            if (lo.sheet_opt_btns[1].contains(px, py)) {
                app.handleAction(.action_sheet_rename);
                return .sheet_rename;
            }
            if (lo.sheet_opt_btns[2].contains(px, py)) {
                app.handleAction(.action_sheet_move);
                return .sheet_move;
            }
            if (lo.sheet_opt_copy_btn.contains(px, py)) {
                app.handleAction(.action_sheet_copy);
                return .sheet_copy;
            }
            if (lo.sheet_opt_cut_btn.contains(px, py)) {
                app.handleAction(.action_sheet_cut);
                return .sheet_cut;
            }
            if (lo.sheet_opt_btns[3].contains(px, py)) {
                app.handleAction(.action_sheet_delete);
                return .sheet_delete;
            }
            if (lo.sheet_opt_btns[4].contains(px, py)) {
                app.handleAction(.action_sheet_info);
                return .sheet_info;
            }
            if (lo.sheet_opt_btns[5].contains(px, py)) {
                app.handleAction(.action_sheet_cancel);
                return .sheet_cancel;
            }
            if (!lo.sheet_opt_card.contains(px, py)) {
                app.handleAction(.action_sheet_cancel);
                return .modal_backdrop_dismiss;
            }
            return .none;
        }

        if (lo.sheet_btns[0].contains(px, py)) {
            app.handleAction(.action_sheet_open);
            return .sheet_open;
        }
        if (lo.sheet_btns[1].contains(px, py)) {
            app.handleAction(.action_sheet_rename);
            return .sheet_rename;
        }
        if (lo.sheet_btns[2].contains(px, py)) {
            app.handleAction(.action_sheet_move);
            return .sheet_move;
        }
        if (lo.sheet_copy_btn.contains(px, py)) {
            app.handleAction(.action_sheet_copy);
            return .sheet_copy;
        }
        if (lo.sheet_cut_btn.contains(px, py)) {
            app.handleAction(.action_sheet_cut);
            return .sheet_cut;
        }
        if (lo.sheet_btns[3].contains(px, py)) {
            app.handleAction(.action_sheet_delete);
            return .sheet_delete;
        }
        if (lo.sheet_btns[4].contains(px, py)) {
            app.handleAction(.action_sheet_info);
            return .sheet_info;
        }
        if (lo.sheet_btns[5].contains(px, py)) {
            app.handleAction(.action_sheet_cancel);
            return .sheet_cancel;
        }
        if (!lo.sheet_card.contains(px, py)) {
            app.handleAction(.action_sheet_cancel);
            return .modal_backdrop_dismiss;
        }
        return .none;
    }

    fn handleInfoSheet(app: *files_app.FilesApp, lo: *const files_layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (lo.info_close_btn.contains(px, py)) {
            app.handleAction(.info_close);
            return .info_close;
        }
        if (!lo.info_card.contains(px, py)) {
            app.handleAction(.info_close);
            return .modal_backdrop_dismiss;
        }
        return .none;
    }

    fn handleTextInput(app: *files_app.FilesApp, lo: *const files_layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (app.input_purpose == .search and lo.input_search_scope_btn.contains(px, py)) {
            app.handleAction(.toggle_search_recursive);
            return .search_scope_toggle;
        }

        const res = app.kb.handleTouchAt(lo.kb_bounds, px, py);
        switch (res) {
            .changed => {
                app.syncFromKeyboard();
                return .input_key;
            },
            .done => {
                app.syncFromKeyboard();
                app.handleAction(.text_input_confirm);
                return .input_confirm;
            },
            .cancelled => {
                app.handleAction(.text_input_cancel);
                return .input_cancel;
            },
            .none => {
                if (!lo.input_card.contains(px, py)) {
                    app.handleAction(.text_input_cancel);
                    return .modal_backdrop_dismiss;
                }
                return .none;
            },
        }
    }

    fn handleMovePicker(app: *files_app.FilesApp, lo: *const files_layout.Layout, input: TouchInput) HitResult {
        if (input.kind == .swipe_left) {
            app.handleAction(.move_next_page);
            return .move_next;
        }
        if (input.kind == .swipe_right) {
            app.handleAction(.move_prev_page);
            return .move_prev;
        }
        if (input.kind != .tap) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (lo.move_cancel_btn.contains(px, py)) {
            app.handleAction(.move_cancel);
            return .move_cancel;
        }
        if (lo.move_confirm_btn.contains(px, py)) {
            app.handleAction(.move_confirm);
            return .move_confirm;
        }
        if (lo.move_prev_btn.contains(px, py)) {
            app.handleAction(.move_prev_page);
            return .move_prev;
        }
        if (lo.move_next_btn.contains(px, py)) {
            app.handleAction(.move_next_page);
            return .move_next;
        }
        for (lo.move_rows[0..lo.move_visible_count], 0..) |r, idx| {
            if (r.contains(px, py)) {
                app.handleAction(.{ .move_select_target = idx });
                return .move_target;
            }
        }
        return .none;
    }

    fn handleDeleteConfirm(app: *files_app.FilesApp, lo: *const files_layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (app.hasSelectedDirForDelete() and lo.delete_recursive_btn.contains(px, py)) {
            app.handleAction(.delete_toggle_recursive);
            return .delete_recursive_toggle;
        }
        if (lo.delete_cancel_btn.contains(px, py)) {
            app.handleAction(.delete_cancel);
            return .delete_cancel;
        }
        if (lo.delete_confirm_btn.contains(px, py)) {
            app.handleAction(.delete_confirm);
            return .delete_confirm;
        }
        return .none;
    }

    fn handleOptimizeConfirm(app: *files_app.FilesApp, lo: *const files_layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (lo.opt_keep_orig_btn.contains(px, py)) {
            app.handleAction(.optimize_toggle_keep_original);
            return .optimize_keep_original_toggle;
        }
        if (lo.opt_cancel_btn.contains(px, py)) {
            app.handleAction(.optimize_cancel);
            return .optimize_cancel;
        }
        if (lo.opt_confirm_btn.contains(px, py)) {
            app.handleAction(.optimize_confirm);
            return .optimize_confirm;
        }
        return .none;
    }
};

fn centerX(r: ui_gfx.Rect) u16 {
    return r.x +| r.w / 2;
}

fn centerY(r: ui_gfx.Rect) u16 {
    return r.y +| r.h / 2;
}

fn findKbChar(lo: *const ui_gfx.keyboard.KeyboardLayout, mode: ui_gfx.keyboard.KeyboardMode, ch: u8) ui_gfx.Rect {
    for (lo.keys) |slot| {
        if (ui_gfx.keyboard.KeyboardState.keyChar(mode, slot)) |c| {
            if (c == ch) return slot.rect;
        }
    }
    unreachable;
}

fn findKbKind(lo: *const ui_gfx.keyboard.KeyboardLayout, kind: ui_gfx.keyboard.KeyKind) ui_gfx.Rect {
    for (lo.keys) |slot| {
        if (slot.kind == kind) return slot.rect;
    }
    unreachable;
}

const HitTestFs = struct {
    entries_root: [12]files_app.FileEntry = undefined,
    count_root: usize = 0,
    mkdir_calls: u32 = 0,
    move_calls: u32 = 0,
    copy_calls: u32 = 0,
    delete_calls: u32 = 0,
    rmdir_rec_calls: u32 = 0,
    open_calls: u32 = 0,
    list_calls: u32 = 0,
    last_mkdir_buf: [files_app.max_name_len]u8 = @splat(0),
    last_mkdir_len: usize = 0,

    fn initSample() HitTestFs {
        var f = HitTestFs{};
        f.entries_root[0] = files_app.FileEntry.init("BOOKS", 0, true);
        f.entries_root[1] = files_app.FileEntry.init("Alpha.EPUB", 100_000, false);
        f.entries_root[2] = files_app.FileEntry.init("Beta.FLAC", 9_000_000, false);
        f.entries_root[3] = files_app.FileEntry.init("Gamma.PGM", 500_000, false);
        f.entries_root[4] = files_app.FileEntry.init("Delta.FWAPP", 64_000, false);
        f.entries_root[5] = files_app.FileEntry.init("Eps.TXT", 4_096, false);
        f.entries_root[6] = files_app.FileEntry.init("Zeta.TXT", 4_096, false);
        f.entries_root[7] = files_app.FileEntry.init("Eta.TXT", 4_096, false);
        f.entries_root[8] = files_app.FileEntry.init("Theta.TXT", 4_096, false);
        f.entries_root[9] = files_app.FileEntry.init("Iota.TXT", 4_096, false);
        f.entries_root[10] = files_app.FileEntry.init("Kappa.TXT", 4_096, false);
        f.entries_root[11] = files_app.FileEntry.init("Lambda.TXT", 4_096, false);
        f.count_root = 12;
        return f;
    }

    fn listDir(ctx: ?*anyopaque, dir_path: []const u8, out: []files_app.FileEntry) files_app.FileError!usize {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.list_calls += 1;
        if (std.mem.eql(u8, dir_path, "/")) {
            @memcpy(out[0..self.count_root], self.entries_root[0..self.count_root]);
            return self.count_root;
        }
        if (std.mem.eql(u8, dir_path, "/BOOKS")) {
            out[0] = files_app.FileEntry.init("Dune_Deep.EPUB", 250_000, false);
            return 1;
        }
        return 0;
    }

    fn mkdir(ctx: ?*anyopaque, _: []const u8, name: []const u8) files_app.FileError!void {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.mkdir_calls += 1;
        const n = @min(name.len, self.last_mkdir_buf.len);
        @memcpy(self.last_mkdir_buf[0..n], name[0..n]);
        self.last_mkdir_len = n;
    }

    fn move(ctx: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8) files_app.FileError!void {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.move_calls += 1;
    }

    fn copy(ctx: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) files_app.FileError!void {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.copy_calls += 1;
    }

    fn deleteEntry(ctx: ?*anyopaque, _: []const u8, _: []const u8, _: bool) files_app.FileError!void {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.delete_calls += 1;
    }

    fn rmdirRecursive(ctx: ?*anyopaque, _: []const u8, _: []const u8) files_app.FileError!void {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.rmdir_rec_calls += 1;
    }

    fn openFile(ctx: ?*anyopaque, _: files_app.FileKind, _: []const u8) bool {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.open_calls += 1;
        return true;
    }
};

test "files TouchController hit-tests header, quick-jump, pagination, action sheet, VirtualKeyboard, move, and delete modals" {
    var fs = HitTestFs.initSample();
    var app = files_app.FilesApp.init();
    app.attachFileOps(.{
        .ctx = &fs,
        .list_dir = HitTestFs.listDir,
        .mkdir = HitTestFs.mkdir,
        .move = HitTestFs.move,
        .copy_entry = HitTestFs.copy,
        .delete_entry = HitTestFs.deleteEntry,
        .rmdir_recursive = HitTestFs.rmdirRecursive,
    });
    app.attachOpenFileHook(.{ .ctx = &fs, .open_fn = HitTestFs.openFile });
    app.onEnter();

    const lo = files_layout.Layout.compute(1072, 1408, &ui_gfx.Theme.epaper_light);

    // Sort pill cycles Name -> Size; sort dir pill flips asc/desc.
    try std.testing.expectEqual(HitResult.header_sort, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.header_sort_pill),
        .y = centerY(lo.header_sort_pill),
    }));
    try std.testing.expectEqual(files_app.SortMode.size, app.sort_mode);
    try std.testing.expect(!app.sort_asc);
    try std.testing.expectEqual(HitResult.header_sort_dir, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.header_sort_dir_pill),
        .y = centerY(lo.header_sort_dir_pill),
    }));
    try std.testing.expect(app.sort_asc);
    // Flip back to descending size (largest first) for remaining assertions.
    _ = TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.header_sort_dir_pill),
        .y = centerY(lo.header_sort_dir_pill),
    });

    // Wired Refresh button re-lists directory.
    const lists_before = fs.list_calls;
    try std.testing.expectEqual(HitResult.breadcrumb_refresh, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.breadcrumb_refresh_pill),
        .y = centerY(lo.breadcrumb_refresh_pill),
    }));
    try std.testing.expectEqual(lists_before + 1, fs.list_calls);

    // Footer Next / Prev paginate 12 entries across 2 pages.
    try std.testing.expectEqual(HitResult.footer_next, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.footer_next_pill),
        .y = centerY(lo.footer_next_pill),
    }));
    try std.testing.expectEqual(@as(usize, 1), app.page_index);
    try std.testing.expectEqual(HitResult.footer_prev, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.footer_prev_pill),
        .y = centerY(lo.footer_prev_pill),
    }));
    try std.testing.expectEqual(@as(usize, 0), app.page_index);

    // Quick-jump chip 1 -> /BOOKS, then tapping root breadcrumb "SD" returns to /.
    try std.testing.expectEqual(HitResult.quick_jump, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.quick_jump_chips[1]),
        .y = centerY(lo.quick_jump_chips[1]),
    }));
    try std.testing.expectEqualStrings("/BOOKS", app.currentPath());
    var segs: [files_layout.max_breadcrumb_segs]files_layout.BreadcrumbSegment = undefined;
    _ = files_layout.computeBreadcrumbSegments(app.currentPath(), lo.breadcrumb_path, ui_gfx.Theme.epaper_light.font(.body), &segs);
    try std.testing.expectEqual(HitResult.breadcrumb_segment, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(segs[0].rect),
        .y = centerY(segs[0].rect),
    }));
    try std.testing.expectEqualStrings("/", app.currentPath());

    // Tap row 1 body -> opens file.
    try std.testing.expectEqual(HitResult.row_activate, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.rows[1].tap_body),
        .y = centerY(lo.rows[1].tap_body),
    }));
    try std.testing.expectEqual(@as(u32, 1), fs.open_calls);

    // Tap NEW pill -> VirtualKeyboard lowercase + Shift uppercase ("aB") -> DONE invokes mkdir.
    try std.testing.expectEqual(HitResult.header_new, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.header_new_pill),
        .y = centerY(lo.header_new_pill),
    }));
    try std.testing.expectEqual(files_app.ModalState.text_input, app.modal);
    const kblo = ui_gfx.keyboard.KeyboardState.computeLayout(lo.kb_bounds);
    const r_a = findKbChar(&kblo, .lower, 'a');
    const r_shift = findKbKind(&kblo, .shift);
    const r_B = findKbChar(&kblo, .upper, 'B');
    const r_done = findKbKind(&kblo, .done);
    try std.testing.expectEqual(HitResult.input_key, TouchController.handleTouch(&app, 1072, 1408, .{ .kind = .tap, .x = centerX(r_a), .y = centerY(r_a) }));
    try std.testing.expectEqual(HitResult.input_key, TouchController.handleTouch(&app, 1072, 1408, .{ .kind = .tap, .x = centerX(r_shift), .y = centerY(r_shift) }));
    try std.testing.expectEqual(HitResult.input_key, TouchController.handleTouch(&app, 1072, 1408, .{ .kind = .tap, .x = centerX(r_B), .y = centerY(r_B) }));
    try std.testing.expectEqualStrings("aB", app.inputText());
    try std.testing.expectEqual(HitResult.input_confirm, TouchController.handleTouch(&app, 1072, 1408, .{ .kind = .tap, .x = centerX(r_done), .y = centerY(r_done) }));
    try std.testing.expectEqual(@as(u32, 1), fs.mkdir_calls);
    try std.testing.expectEqualStrings("aB", fs.last_mkdir_buf[0..fs.last_mkdir_len]);

    // Tap row 1 `...` (Beta.FLAC) -> MOVE -> MOVE HERE.
    try std.testing.expectEqual(HitResult.row_action_menu, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.rows[1].action_btn),
        .y = centerY(lo.rows[1].action_btn),
    }));
    try std.testing.expectEqual(HitResult.sheet_move, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.sheet_btns[2]),
        .y = centerY(lo.sheet_btns[2]),
    }));
    try std.testing.expectEqual(HitResult.move_target, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.move_rows[1]),
        .y = centerY(lo.move_rows[1]),
    }));
    try std.testing.expectEqual(HitResult.move_confirm, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.move_confirm_btn),
        .y = centerY(lo.move_confirm_btn),
    }));
    try std.testing.expectEqual(@as(u32, 1), fs.move_calls);

    // Long press folder row 0 -> DELETE -> toggle recursive -> confirm calls rmdir_recursive.
    try std.testing.expectEqual(HitResult.row_action_menu, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .long_press,
        .x = centerX(lo.rows[0].card),
        .y = centerY(lo.rows[0].card),
    }));
    try std.testing.expectEqual(HitResult.sheet_delete, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.sheet_btns[3]),
        .y = centerY(lo.sheet_btns[3]),
    }));
    try std.testing.expectEqual(HitResult.delete_recursive_toggle, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.delete_recursive_btn),
        .y = centerY(lo.delete_recursive_btn),
    }));
    try std.testing.expect(app.delete_recursive);
    try std.testing.expectEqual(HitResult.delete_confirm, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.delete_confirm_btn),
        .y = centerY(lo.delete_confirm_btn),
    }));
    try std.testing.expectEqual(@as(u32, 1), fs.rmdir_rec_calls);
}

test "files TouchController bulk pagination (< / >), clipboard copy/paste across navigation, search, and keep-original optimize" {
    const OptSink = struct {
        calls: u32 = 0,
        keep_calls: u32 = 0,
        fn run(ctx: ?*anyopaque, _: []const u8) files_app.OptimizeError!files_app.OptimizeReport {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            return .{ .saved_bytes = 500, .original_bytes = 1000, .optimized_bytes = 500, .pages = 10 };
        }
        fn runKeep(ctx: ?*anyopaque, _: []const u8) files_app.OptimizeError!files_app.OptimizeReport {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.keep_calls += 1;
            return .{ .saved_bytes = 400, .original_bytes = 1000, .optimized_bytes = 600, .pages = 10 };
        }
    };

    var fs = HitTestFs.initSample();
    var opt = OptSink{};
    var app = files_app.FilesApp.init();
    app.attachFileOps(.{
        .ctx = &fs,
        .list_dir = HitTestFs.listDir,
        .move = HitTestFs.move,
        .copy_entry = HitTestFs.copy,
        .delete_entry = HitTestFs.deleteEntry,
    });
    app.setOptimizeHook(.{ .ctx = &opt, .optimize_fn = OptSink.run, .optimize_keep_fn = OptSink.runKeep });
    app.onEnter();

    const lo = files_layout.Layout.compute(1072, 1408, &ui_gfx.Theme.epaper_light);

    // Single-file optimize with Keep Original toggle checked -> calls optimize_keep_fn.
    try std.testing.expectEqual(HitResult.row_action_menu, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.rows[1].action_btn),
        .y = centerY(lo.rows[1].action_btn),
    }));
    try std.testing.expectEqual(HitResult.sheet_optimize, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.sheet_opt_btns[6]),
        .y = centerY(lo.sheet_opt_btns[6]),
    }));
    try std.testing.expectEqual(HitResult.optimize_keep_original_toggle, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.opt_keep_orig_btn),
        .y = centerY(lo.opt_keep_orig_btn),
    }));
    try std.testing.expect(app.optimize_keep_original);
    try std.testing.expectEqual(HitResult.optimize_confirm, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.opt_confirm_btn),
        .y = centerY(lo.opt_confirm_btn),
    }));
    try std.testing.expectEqual(@as(u32, 1), opt.keep_calls);
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    // Enter Bulk Mode -> compact `<` / `>` buttons paginate while staying in Bulk Mode (RA8FW-2599).
    try std.testing.expectEqual(HitResult.breadcrumb_select, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.breadcrumb_select_pill),
        .y = centerY(lo.breadcrumb_select_pill),
    }));
    try std.testing.expect(app.bulk_mode);
    try std.testing.expectEqual(HitResult.bulk_next, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.bulk_next_btn),
        .y = centerY(lo.bulk_next_btn),
    }));
    try std.testing.expectEqual(@as(usize, 1), app.page_index);
    try std.testing.expect(app.bulk_mode);
    try std.testing.expectEqual(HitResult.bulk_prev, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.bulk_prev_btn),
        .y = centerY(lo.bulk_prev_btn),
    }));
    try std.testing.expectEqual(@as(usize, 0), app.page_index);

    // Bulk Copy -> navigate to /BOOKS -> persistent Clipboard Banner -> Paste Here (RA8FW-2646).
    try std.testing.expectEqual(HitResult.bulk_row_toggle, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.rows[1].card),
        .y = centerY(lo.rows[1].card),
    }));
    try std.testing.expectEqual(HitResult.bulk_copy, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.bulk_copy_btn),
        .y = centerY(lo.bulk_copy_btn),
    }));
    try std.testing.expect(app.clipboard.isActive());
    try std.testing.expect(!app.bulk_mode);

    try std.testing.expectEqual(HitResult.quick_jump, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.quick_jump_chips[1]),
        .y = centerY(lo.quick_jump_chips[1]),
    }));
    try std.testing.expectEqualStrings("/BOOKS", app.currentPath());
    try std.testing.expect(app.clipboard.isActive());

    const lo_clip = files_layout.Layout.computeForApp(1072, 1408, &ui_gfx.Theme.epaper_light, true);
    try std.testing.expectEqual(HitResult.clipboard_paste, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo_clip.clipboard_paste_btn),
        .y = centerY(lo_clip.clipboard_paste_btn),
    }));
    try std.testing.expectEqual(@as(u32, 1), fs.copy_calls);
    try std.testing.expectEqual(HitResult.clipboard_clear, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo_clip.clipboard_clear_btn),
        .y = centerY(lo_clip.clipboard_clear_btn),
    }));
    try std.testing.expect(!app.clipboard.isActive());

    // Search pill -> type "dune" -> toggle All SD recursive search finds /BOOKS/Dune_Deep.EPUB (RA8FW-2643).
    _ = TouchController.handleTouch(&app, 1072, 1408, .{ .kind = .tap, .x = centerX(lo.quick_jump_chips[0]), .y = centerY(lo.quick_jump_chips[0]) });
    try std.testing.expectEqual(HitResult.header_search, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.header_search_pill),
        .y = centerY(lo.header_search_pill),
    }));
    const kblo = ui_gfx.keyboard.KeyboardState.computeLayout(lo.kb_bounds);
    for ("dune") |ch| {
        const kr = findKbChar(&kblo, .lower, ch);
        _ = TouchController.handleTouch(&app, 1072, 1408, .{ .kind = .tap, .x = centerX(kr), .y = centerY(kr) });
    }
    try std.testing.expectEqual(@as(usize, 0), app.visibleCount()); // none in "/"
    try std.testing.expectEqual(HitResult.search_scope_toggle, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.input_search_scope_btn),
        .y = centerY(lo.input_search_scope_btn),
    }));
    try std.testing.expect(app.search_recursive);
    try std.testing.expectEqual(@as(usize, 1), app.visibleCount()); // finds /BOOKS/Dune_Deep.EPUB
    const r_done = findKbKind(&kblo, .done);
    try std.testing.expectEqual(HitResult.input_confirm, TouchController.handleTouch(&app, 1072, 1408, .{ .kind = .tap, .x = centerX(r_done), .y = centerY(r_done) }));
    try std.testing.expectEqual(HitResult.search_clear, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.search_clear_pill),
        .y = centerY(lo.search_clear_pill),
    }));
    try std.testing.expect(!app.isSearchBarVisible());
}
