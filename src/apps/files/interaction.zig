//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure-Zig zero-heap touch hit-testing for the first-party File Explorer app,
//! driven strictly by single-source geometry from `src/apps/files/layout.zig`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const files_app = @import("app.zig");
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
    header_new,
    header_sort,
    breadcrumb_select,
    breadcrumb_up,
    quick_jump,
    row_activate,
    row_action_menu,
    bulk_row_toggle,
    bulk_all,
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
    delete_confirm,
    delete_cancel,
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
        const lo = files_layout.Layout.compute(vw, vh, &ui_gfx.Theme.epaper_light);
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

        if (input.kind == .tap) {
            if (lo.header_back_pill.contains(px, py)) {
                app.handleAction(.go_home);
                return .header_back;
            }
            if (lo.header_new_pill.contains(px, py)) {
                app.handleAction(.open_new_folder);
                return .header_new;
            }
            if (lo.header_sort_pill.contains(px, py)) {
                app.handleAction(.cycle_sort);
                return .header_sort;
            }
            if (lo.breadcrumb_select_pill.contains(px, py)) {
                if (app.bulk_mode) {
                    app.handleAction(.exit_bulk_mode);
                } else {
                    app.handleAction(.enter_bulk_mode);
                }
                return .breadcrumb_select;
            }
            if (lo.breadcrumb_up_pill.contains(px, py)) {
                if (!app.isAtRoot()) {
                    app.handleAction(.navigate_up);
                    return .breadcrumb_up;
                }
                return .none;
            }
            for (lo.quick_jump_chips, 0..) |chip, idx| {
                if (chip.contains(px, py)) {
                    app.handleAction(.{ .quick_jump = files_app.QuickJump.all[idx] });
                    return .quick_jump;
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
        for (lo.rows[0..lo.visible_row_count], 0..) |row, i| {
            if (start_idx + i >= app.entry_count) break;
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

        if (lo.input_clear_btn.contains(px, py)) {
            app.handleAction(.text_input_clear);
            return .input_clear;
        }
        if (lo.input_del_btn.contains(px, py)) {
            app.handleAction(.text_input_backspace);
            return .input_backspace;
        }
        if (lo.input_cancel_btn.contains(px, py)) {
            app.handleAction(.text_input_cancel);
            return .input_cancel;
        }
        if (lo.input_confirm_btn.contains(px, py)) {
            app.handleAction(.text_input_confirm);
            return .input_confirm;
        }
        for (0..files_layout.keypad_rows) |ri| {
            for (0..files_layout.keypad_cols) |ci| {
                if (lo.keypad_keys[ri][ci].contains(px, py)) {
                    app.handleAction(.{ .text_input_char = files_layout.keypad_chars[ri][ci] });
                    return .input_key;
                }
            }
        }
        return .none;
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

const HitTestFs = struct {
    entries_root: [12]files_app.FileEntry = undefined,
    count_root: usize = 0,
    mkdir_calls: u32 = 0,
    move_calls: u32 = 0,
    delete_calls: u32 = 0,
    open_calls: u32 = 0,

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
        if (std.mem.eql(u8, dir_path, "/")) {
            @memcpy(out[0..self.count_root], self.entries_root[0..self.count_root]);
            return self.count_root;
        }
        return 0;
    }

    fn mkdir(ctx: ?*anyopaque, _: []const u8, _: []const u8) files_app.FileError!void {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.mkdir_calls += 1;
    }

    fn move(ctx: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8) files_app.FileError!void {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.move_calls += 1;
    }

    fn deleteEntry(ctx: ?*anyopaque, _: []const u8, _: []const u8, _: bool) files_app.FileError!void {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.delete_calls += 1;
    }

    fn openFile(ctx: ?*anyopaque, _: files_app.FileKind, _: []const u8) bool {
        const self: *HitTestFs = @ptrCast(@alignCast(ctx.?));
        self.open_calls += 1;
        return true;
    }
};

test "files TouchController hit-tests header, quick-jump, pagination, action sheet, keypad, move, and delete modals" {
    var fs = HitTestFs.initSample();
    var app = files_app.FilesApp.init();
    app.attachFileOps(.{
        .ctx = &fs,
        .list_dir = HitTestFs.listDir,
        .mkdir = HitTestFs.mkdir,
        .move = HitTestFs.move,
        .delete_entry = HitTestFs.deleteEntry,
    });
    app.attachOpenFileHook(.{ .ctx = &fs, .open_fn = HitTestFs.openFile });
    app.onEnter();

    const lo = files_layout.Layout.compute(1072, 1408, &ui_gfx.Theme.epaper_light);

    // Sort pill cycles Name -> Size.
    try std.testing.expectEqual(HitResult.header_sort, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.header_sort_pill),
        .y = centerY(lo.header_sort_pill),
    }));
    try std.testing.expectEqual(files_app.SortMode.size, app.sort_mode);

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

    // Quick-jump chip 1 -> /BOOKS, then UP returns to /.
    try std.testing.expectEqual(HitResult.quick_jump, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.quick_jump_chips[1]),
        .y = centerY(lo.quick_jump_chips[1]),
    }));
    try std.testing.expectEqualStrings("/BOOKS", app.currentPath());
    try std.testing.expectEqual(HitResult.breadcrumb_up, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.breadcrumb_up_pill),
        .y = centerY(lo.breadcrumb_up_pill),
    }));
    try std.testing.expectEqualStrings("/", app.currentPath());

    // Tap row 1 body -> opens file.
    try std.testing.expectEqual(HitResult.row_activate, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.rows[1].tap_body),
        .y = centerY(lo.rows[1].tap_body),
    }));
    try std.testing.expectEqual(@as(u32, 1), fs.open_calls);

    // Tap NEW pill -> keypad entry -> SAVE invokes mkdir.
    try std.testing.expectEqual(HitResult.header_new, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.header_new_pill),
        .y = centerY(lo.header_new_pill),
    }));
    try std.testing.expectEqual(files_app.ModalState.text_input, app.modal);
    try std.testing.expectEqual(HitResult.input_key, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.keypad_keys[2][0]), // 'A'
        .y = centerY(lo.keypad_keys[2][0]),
    }));
    try std.testing.expectEqualStrings("A", app.inputText());
    try std.testing.expectEqual(HitResult.input_confirm, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.input_confirm_btn),
        .y = centerY(lo.input_confirm_btn),
    }));
    try std.testing.expectEqual(@as(u32, 1), fs.mkdir_calls);

    // Tap row 1 `...` (Beta.FLAC under .size sort -> standard 6-btn Action Sheet) -> MOVE -> MOVE HERE.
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

    // Long press folder row 0 (non-optimizable -> standard 6-btn Action Sheet) -> INFO -> CLOSE.
    try std.testing.expectEqual(HitResult.row_action_menu, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .long_press,
        .x = centerX(lo.rows[0].card),
        .y = centerY(lo.rows[0].card),
    }));
    try std.testing.expectEqual(files_app.ModalState.action_sheet, app.modal);
    try std.testing.expectEqual(HitResult.sheet_info, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.sheet_btns[4]),
        .y = centerY(lo.sheet_btns[4]),
    }));
    try std.testing.expectEqual(files_app.ModalState.info_sheet, app.modal);
    try std.testing.expectEqual(HitResult.info_close, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.info_close_btn),
        .y = centerY(lo.info_close_btn),
    }));
    try std.testing.expectEqual(files_app.ModalState.none, app.modal);

    // Long press row 1 (Beta.FLAC -> standard 6-btn Action Sheet) -> DELETE -> DELETE confirm.
    try std.testing.expectEqual(HitResult.row_action_menu, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .long_press,
        .x = centerX(lo.rows[1].tap_body),
        .y = centerY(lo.rows[1].tap_body),
    }));
    try std.testing.expectEqual(HitResult.sheet_delete, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.sheet_btns[3]),
        .y = centerY(lo.sheet_btns[3]),
    }));
    try std.testing.expectEqual(HitResult.delete_confirm, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.delete_confirm_btn),
        .y = centerY(lo.delete_confirm_btn),
    }));
    try std.testing.expectEqual(@as(u32, 1), fs.delete_calls);
}

test "files TouchController bulk mode bar and destructive optimize confirm-before-execute" {
    const OptSink = struct {
        calls: u32 = 0,
        fn run(ctx: ?*anyopaque, _: []const u8) files_app.OptimizeError!files_app.OptimizeReport {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            return .{ .saved_bytes = 500, .original_bytes = 1000, .optimized_bytes = 500, .pages = 10 };
        }
    };

    var fs = HitTestFs.initSample();
    var opt = OptSink{};
    var app = files_app.FilesApp.init();
    app.attachFileOps(.{
        .ctx = &fs,
        .list_dir = HitTestFs.listDir,
        .move = HitTestFs.move,
        .delete_entry = HitTestFs.deleteEntry,
    });
    app.setOptimizeHook(.{ .ctx = &opt, .optimize_fn = OptSink.run });
    app.onEnter();

    const lo = files_layout.Layout.compute(1072, 1408, &ui_gfx.Theme.epaper_light);

    // Single-file optimize from Action Sheet on Alpha.EPUB: opens modal, cancel does not run, confirm runs.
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
    try std.testing.expectEqual(files_app.ModalState.optimize_confirm, app.modal);
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    try std.testing.expectEqual(HitResult.optimize_cancel, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.opt_cancel_btn),
        .y = centerY(lo.opt_cancel_btn),
    }));
    try std.testing.expectEqual(files_app.ModalState.none, app.modal);
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    // Enter Bulk Mode via Select pill, toggle row 1 (Alpha.EPUB), tap Bulk Optimize -> Confirm.
    try std.testing.expectEqual(HitResult.breadcrumb_select, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.breadcrumb_select_pill),
        .y = centerY(lo.breadcrumb_select_pill),
    }));
    try std.testing.expect(app.bulk_mode);

    try std.testing.expectEqual(HitResult.bulk_row_toggle, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.rows[1].card),
        .y = centerY(lo.rows[1].card),
    }));
    try std.testing.expectEqual(@as(usize, 1), app.selectedCount());

    try std.testing.expectEqual(HitResult.bulk_all, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.bulk_all_btn),
        .y = centerY(lo.bulk_all_btn),
    }));
    try std.testing.expectEqual(@as(usize, 12), app.selectedCount());

    try std.testing.expectEqual(HitResult.bulk_optimize, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.bulk_opt_btn),
        .y = centerY(lo.bulk_opt_btn),
    }));
    try std.testing.expectEqual(files_app.ModalState.optimize_confirm, app.modal);
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    try std.testing.expectEqual(HitResult.optimize_confirm, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.opt_confirm_btn),
        .y = centerY(lo.opt_confirm_btn),
    }));
    try std.testing.expectEqual(@as(u32, 1), opt.calls);
    try std.testing.expect(!app.bulk_mode);

    // Re-enter bulk mode and exit via Done button.
    try std.testing.expectEqual(HitResult.breadcrumb_select, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.breadcrumb_select_pill),
        .y = centerY(lo.breadcrumb_select_pill),
    }));
    try std.testing.expectEqual(HitResult.bulk_done, TouchController.handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = centerX(lo.bulk_done_btn),
        .y = centerY(lo.bulk_done_btn),
    }));
    try std.testing.expect(!app.bulk_mode);
}
