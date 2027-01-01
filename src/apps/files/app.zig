//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! editorial E-Ink File Explorer application controller (`files`).
//! Zero-heap freestanding state machine supporting directory browsing, sorting,
//! quick-jump shortcuts, pagination, action sheet, rename/new-folder text input,
//! move folder picker, delete confirmation, and honest SD/error states.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const hooks = @import("root.zig");
const bulk = @import("bulk.zig");
const features = @import("features.zig");

pub const max_name_len = hooks.max_name_len;
pub const max_path_len = hooks.max_path_len;
pub const max_dir_entries = hooks.max_dir_entries;
pub const max_move_targets = hooks.max_move_targets;
pub const default_toast_ttl_ms: u32 = 3000;

pub const EntryKind = hooks.EntryKind;
pub const FileKind = hooks.FileKind;
pub const FileEntry = hooks.FileEntry;
pub const FileError = hooks.FileError;
pub const StorageSpace = hooks.StorageSpace;
pub const FileOpsHook = hooks.FileOpsHook;
pub const FsBackend = hooks.FsBackend;
pub const OpenFileHook = hooks.OpenFileHook;
pub const LaunchHomeHook = hooks.LaunchHomeHook;
pub const TextInputPurpose = hooks.TextInputPurpose;
pub const TextInputHook = hooks.TextInputHook;
pub const OptimizeError = hooks.OptimizeError;
pub const OptimizeReport = hooks.OptimizeReport;
pub const OptimizeFileHook = hooks.OptimizeFileHook;
pub const TypeFilter = features.TypeFilter;
pub const ClipboardOp = features.ClipboardOp;
pub const ClipboardState = features.ClipboardState;
pub const SearchResult = features.SearchResult;
pub const isOptimizableExt = hooks.isOptimizableExt;
pub const isValidEntryName = hooks.isValidEntryName;
pub const normalizePath = hooks.normalizePath;
pub const joinPath = hooks.joinPath;
pub const parentPath = hooks.parentPath;
pub const formatSize = hooks.formatSize;
pub const formatModDate = hooks.formatModDate;
pub const formatModDateTime = hooks.formatModDateTime;
pub const formatStorageSpace = hooks.formatStorageSpace;

pub const SortMode = enum(u8) {
    name,
    size,
    entry_type,
    date,

    pub fn next(self: SortMode) SortMode {
        return switch (self) {
            .name => .size,
            .size => .entry_type,
            .entry_type => .date,
            .date => .name,
        };
    }

    pub fn defaultAsc(self: SortMode) bool {
        return switch (self) {
            .name, .entry_type => true,
            .size, .date => false,
        };
    }

    pub fn shortLabel(self: SortMode) []const u8 {
        return switch (self) {
            .name => "Name",
            .size => "Size",
            .entry_type => "Type",
            .date => "Date",
        };
    }

    pub fn pillLabel(self: SortMode) []const u8 {
        return switch (self) {
            .name => "Sort: Name",
            .size => "Sort: Size",
            .entry_type => "Sort: Type",
            .date => "Sort: Date",
        };
    }

    pub fn shortLabelWithDir(self: SortMode, asc: bool) []const u8 {
        return switch (self) {
            .name => if (asc) "Name ^" else "Name v",
            .size => if (asc) "Size ^" else "Size v",
            .entry_type => if (asc) "Type ^" else "Type v",
            .date => if (asc) "Date ^" else "Date v",
        };
    }

    pub fn pillLabelWithDir(self: SortMode, asc: bool) []const u8 {
        return switch (self) {
            .name => if (asc) "Sort: Name ^" else "Sort: Name v",
            .size => if (asc) "Sort: Size ^" else "Sort: Size v",
            .entry_type => if (asc) "Sort: Type ^" else "Sort: Type v",
            .date => if (asc) "Sort: Date ^" else "Sort: Date v",
        };
    }
};

pub const QuickJump = enum(u8) {
    root,
    books,
    music,
    photos,
    apps,

    pub const all = [_]QuickJump{ .root, .books, .music, .photos, .apps };

    pub fn label(self: QuickJump) []const u8 {
        return switch (self) {
            .root => "Root",
            .books => "Books",
            .music => "Music",
            .photos => "Photos",
            .apps => "Apps",
        };
    }

    pub fn path(self: QuickJump) []const u8 {
        return switch (self) {
            .root => "/",
            .books => "/BOOKS",
            .music => "/MUSIC",
            .photos => "/DCIM/RA8CAM",
            .apps => "/APPS",
        };
    }
};

pub const default_move_roots = [_][]const u8{
    "/",
    "/BOOKS",
    "/MUSIC",
    "/DCIM/RA8CAM",
    "/APPS",
    "/NOTES",
};

pub const ModalState = enum(u8) {
    none,
    action_sheet,
    info_sheet,
    text_input,
    move_picker,
    delete_confirm,
    optimize_confirm,
};

pub const ToastNotice = enum(u8) {
    none,
    created,
    renamed,
    moved,
    deleted,
    opened,
    cannot_open,
    sd_not_mounted,
    name_exists,
    dir_not_empty,
    invalid_name,
    not_found,
    read_only,
    disk_full,
    io_failed,
    unsupported,
    bulk_empty,
    optimize_ok,
    optimize_low_space,
    optimize_verify_failed,
    optimize_unavailable,
    optimize_none_selected,
    copied,
    cut,
    pasted,
    clipboard_empty,

    pub fn fromFileError(err: FileError) ToastNotice {
        return switch (err) {
            error.SdNotMounted => .sd_not_mounted,
            error.NameExists => .name_exists,
            error.DirNotEmpty => .dir_not_empty,
            error.InvalidName => .invalid_name,
            error.NotFound => .not_found,
            error.ReadOnly => .read_only,
            error.DiskFull => .disk_full,
            error.IoFailed => .io_failed,
            error.Unsupported => .unsupported,
        };
    }

    pub fn label(self: ToastNotice) []const u8 {
        return switch (self) {
            .none => "",
            .created => "FOLDER CREATED",
            .renamed => "RENAMED",
            .moved => "MOVED",
            .deleted => "DELETED",
            .opened => "OPENED",
            .cannot_open => "CANNOT OPEN",
            .sd_not_mounted => "SD card not inserted",
            .name_exists => "Name already exists",
            .dir_not_empty => "Folder is not empty",
            .invalid_name => "Invalid file name",
            .not_found => "File not found",
            .read_only => "SD card is read-only",
            .disk_full => "SD card is full",
            .io_failed => "Could not read SD card",
            .unsupported => "File type not supported",
            .bulk_empty => "No items selected",
            .optimize_ok => "Optimized",
            .optimize_low_space => "Low space: original kept",
            .optimize_verify_failed => "Verify failed: original kept",
            .optimize_unavailable => "Optimize unavailable",
            .optimize_none_selected => "No EPUB/CBZ selected",
            .copied => "COPIED TO CLIPBOARD",
            .cut => "CUT TO CLIPBOARD",
            .pasted => "PASTED",
            .clipboard_empty => "Clipboard empty",
        };
    }
};

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    quality_gc16,
};

pub const Action = union(enum) {
    refresh,
    navigate_to: []const u8,
    navigate_up,
    quick_jump: QuickJump,
    cycle_sort,
    toggle_sort_dir,
    set_sort: SortMode,
    set_type_filter: TypeFilter,
    open_search,
    close_search,
    toggle_search_recursive,
    set_search_query: []const u8,
    clear_search,
    activate_row: usize,
    open_action_sheet: usize,
    next_page,
    prev_page,
    jump_pages: i16,
    action_sheet_open,
    action_sheet_optimize,
    action_sheet_rename,
    action_sheet_move,
    action_sheet_copy,
    action_sheet_cut,
    action_sheet_delete,
    action_sheet_info,
    action_sheet_cancel,
    info_close,
    open_new_folder,
    enter_bulk_mode,
    exit_bulk_mode,
    bulk_toggle_row: usize,
    bulk_select_all,
    bulk_clear_selection,
    bulk_copy,
    bulk_cut,
    bulk_move,
    bulk_delete,
    bulk_optimize,
    clipboard_paste,
    clipboard_clear,
    optimize_toggle_keep_original,
    optimize_confirm,
    optimize_cancel,
    text_input_char: u8,
    text_input_backspace,
    text_input_clear,
    text_input_set: []const u8,
    text_input_confirm,
    text_input_cancel,
    move_select_target: usize,
    move_next_page,
    move_prev_page,
    move_confirm,
    move_cancel,
    delete_toggle_recursive,
    delete_confirm,
    delete_cancel,
    dismiss_toast,
    go_home,
};

pub const MoveTarget = struct {
    path_buf: [max_path_len]u8 = @splat(0),
    path_len: u8 = 0,

    pub fn path(self: *const MoveTarget) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

pub const FilesApp = struct {
    pub const app_id: []const u8 = "files";
    pub const display_name: []const u8 = "Files";
    pub const app_title: []const u8 = "Files";

    file_ops: FileOpsHook = .{},
    open_hook: OpenFileHook = .{},
    launch_home: LaunchHomeHook = .{},
    text_input_hook: TextInputHook = .{},
    optimize_hook: ?OptimizeFileHook = null,

    path_buf: [max_path_len]u8 = initRootPathBuf(),
    path_len: u8 = 1,

    entries: [max_dir_entries]FileEntry = @splat(.{}),
    entry_count: usize = 0,
    sd_mounted: bool = false,

    bulk_mode: bool = false,
    selected_flags: [max_dir_entries]bool = @splat(false),
    bulk_move_pending: bool = false,
    bulk_delete_pending: bool = false,
    optimize_bulk_pending: bool = false,
    delete_recursive: bool = false,
    optimize_keep_original: bool = false,

    sort_mode: SortMode = .name,
    sort_asc: bool = true,
    type_filter: TypeFilter = .all,
    page_index: usize = 0,
    rows_per_page: usize = 10,

    modal: ModalState = .none,
    selected_entry_idx: usize = 0,

    kb: ui_gfx.keyboard.KeyboardState = .{},
    input_purpose: TextInputPurpose = .new_folder,
    input_buf: [max_name_len]u8 = @splat(0),
    input_len: u8 = 0,
    external_keyboard_active: bool = false,

    search_buf: [max_name_len]u8 = @splat(0),
    search_len: u8 = 0,
    search_recursive: bool = false,
    search_bar_open: bool = false,
    filtered_indices: [max_dir_entries]u16 = @splat(0),
    filtered_count: usize = 0,
    search_results: [features.max_search_results]SearchResult = @splat(.{}),
    search_result_count: usize = 0,
    search_scan_buf: [if (builtin.os.tag == .freestanding) 8 else 16]FileEntry = @splat(.{}),

    clipboard: ClipboardState = .{},
    storage_free_bytes: u64 = 0,
    storage_total_bytes: u64 = 0,
    storage_valid: bool = false,

    move_targets: [max_move_targets]MoveTarget = @splat(.{}),
    move_target_count: usize = 0,
    move_selected_idx: usize = 0,
    move_page_index: usize = 0,
    move_rows_per_page: usize = 6,

    toast: ToastNotice = .none,
    toast_ttl_ms: u32 = 0,
    toast_msg_buf: [64]u8 = @splat(0),
    toast_msg_len: u8 = 0,

    dirty_refresh: RefreshHint = .quality_gc16,
    settle_gc16_ms: u32 = 0,
    exit_requested: bool = false,
    active: bool = false,

    fn initRootPathBuf() [max_path_len]u8 {
        var b: [max_path_len]u8 = @splat(0);
        b[0] = '/';
        return b;
    }

    pub fn init() FilesApp {
        return .{};
    }

    /// Initializes `FilesApp` strictly in-place to avoid staging on small MCU stacks.
    pub fn initInPlace(self: *FilesApp) void {
        @memset(std.mem.asBytes(self), 0);
        self.optimize_hook = null;
        self.kb = .{};
        self.sort_asc = true;
        self.path_buf[0] = '/';
        self.path_len = 1;
        self.rows_per_page = 10;
        self.move_rows_per_page = 6;
        self.dirty_refresh = .quality_gc16;
    }

    pub fn attachFileOps(self: *FilesApp, hook: FileOpsHook) void {
        self.file_ops = hook;
    }
    pub fn attachFsBackend(self: *FilesApp, hook: FsBackend) void {
        self.file_ops = hook;
    }
    pub fn attachOpenFileHook(self: *FilesApp, hook: OpenFileHook) void {
        self.open_hook = hook;
    }
    pub fn attachLaunchHomeHook(self: *FilesApp, hook: LaunchHomeHook) void {
        self.launch_home = hook;
    }
    pub fn attachTextInputHook(self: *FilesApp, hook: TextInputHook) void {
        self.text_input_hook = hook;
    }
    pub fn setOptimizeHook(self: *FilesApp, hook: ?OptimizeFileHook) void {
        self.optimize_hook = hook;
    }
    pub fn setStorageSpace(self: *FilesApp, free_bytes: u64, total_bytes: u64) void {
        self.storage_free_bytes = free_bytes;
        self.storage_total_bytes = total_bytes;
        self.storage_valid = total_bytes > 0;
        self.dirty_refresh = .fast_du;
    }
    pub fn enterBulkMode(self: *FilesApp) void {
        bulk.enterBulkMode(self);
    }
    pub fn exitBulkMode(self: *FilesApp) void {
        bulk.exitBulkMode(self);
    }
    pub fn toggleSelectIndex(self: *FilesApp, idx: usize) void {
        bulk.toggleSelectIndex(self, idx);
    }
    pub fn isIndexSelected(self: *const FilesApp, idx: usize) bool {
        return idx < self.entry_count and self.selected_flags[idx];
    }
    pub fn selectAll(self: *FilesApp) void {
        bulk.selectAll(self);
    }
    pub fn clearSelection(self: *FilesApp) void {
        bulk.clearSelection(self);
    }
    pub fn selectedCount(self: *const FilesApp) usize {
        return bulk.selectedCount(self);
    }
    pub fn selectedOptimizableCount(self: *const FilesApp) usize {
        return bulk.selectedOptimizableCount(self);
    }
    pub fn isSelectedEntryOptimizable(self: *const FilesApp) bool {
        const e = self.selectedEntry() orelse return false;
        return !e.is_dir and hooks.isOptimizableExt(e.name());
    }
    pub fn hasSelectedDirForDelete(self: *const FilesApp) bool {
        if (self.bulk_delete_pending) {
            for (0..self.entry_count) |i| {
                if (self.selected_flags[i] and self.entries[i].is_dir) return true;
            }
            return false;
        }
        return if (self.selectedEntry()) |e| e.is_dir else false;
    }
    pub fn startBulkMove(self: *FilesApp) void {
        bulk.startBulkMove(self);
    }
    pub fn startBulkDelete(self: *FilesApp) void {
        bulk.startBulkDelete(self);
    }
    pub fn startBulkOptimize(self: *FilesApp) void {
        bulk.startBulkOptimize(self);
    }
    pub fn confirmBulkDelete(self: *FilesApp) void {
        bulk.confirmBulkDelete(self);
    }
    pub fn confirmOptimize(self: *FilesApp) void {
        bulk.confirmOptimize(self);
    }
    pub fn syncFromKeyboard(self: *FilesApp) void {
        features.syncFromKeyboard(self);
    }
    pub fn clearSearchState(self: *FilesApp) void {
        self.search_len = 0;
        self.search_recursive = false;
        self.search_bar_open = false;
        self.search_result_count = 0;
    }

    pub fn toastText(self: *const FilesApp) []const u8 {
        if (self.toast == .none) return "";
        if (self.toast_msg_len > 0) return self.toast_msg_buf[0..self.toast_msg_len];
        return self.toast.label();
    }

    pub fn onEnter(self: *FilesApp) void {
        if (self.path_len == 0 or self.path_buf[0] != '/') {
            self.path_buf[0] = '/';
            self.path_len = 1;
        }
        if (self.rows_per_page == 0) self.rows_per_page = 10;
        if (self.move_rows_per_page == 0) self.move_rows_per_page = 6;
        if (self.kb.max_len == 0) {
            self.kb = .{};
            self.sort_asc = true;
        }
        self.active = true;
        self.exit_requested = false;
        self.modal = .none;
        self.external_keyboard_active = false;
        self.bulk_mode = false;
        @memset(&self.selected_flags, false);
        self.bulk_move_pending = false;
        self.bulk_delete_pending = false;
        self.optimize_bulk_pending = false;
        self.refreshDir(false);
        self.dirty_refresh = .quality_gc16;
    }

    pub fn onResume(self: *FilesApp) void {
        self.active = true;
        self.refreshDir(false);
        self.dirty_refresh = .quality_gc16;
    }

    pub fn onSuspend(self: *FilesApp) void {
        self.active = false;
        self.modal = .none;
        self.external_keyboard_active = false;
        self.exitBulkMode();
    }

    pub fn deinit(self: *FilesApp) void {
        self.active = false;
        self.modal = .none;
        self.external_keyboard_active = false;
        self.exitBulkMode();
    }

    pub fn currentPath(self: *const FilesApp) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn isAtRoot(self: *const FilesApp) bool {
        return self.path_len == 1 and self.path_buf[0] == '/';
    }

    pub fn inputText(self: *const FilesApp) []const u8 {
        return self.input_buf[0..self.input_len];
    }

    pub fn searchQuery(self: *const FilesApp) []const u8 {
        return self.search_buf[0..self.search_len];
    }

    pub fn isSearchBarVisible(self: *const FilesApp) bool {
        return self.search_bar_open or self.search_len > 0 or self.search_recursive;
    }

    pub fn isRecursiveSearchActive(self: *const FilesApp) bool {
        return self.search_recursive and self.search_len > 0;
    }

    pub fn isViewFiltered(self: *const FilesApp) bool {
        return self.type_filter != .all or self.search_len > 0;
    }

    pub fn visibleCount(self: *const FilesApp) usize {
        if (self.isRecursiveSearchActive()) return self.search_result_count;
        if (self.isViewFiltered()) return self.filtered_count;
        return self.entry_count;
    }

    pub fn visibleToRawIndex(self: *const FilesApp, vis_idx: usize) ?usize {
        if (self.isRecursiveSearchActive()) return null;
        if (self.isViewFiltered()) {
            if (vis_idx >= self.filtered_count) return null;
            const raw: usize = self.filtered_indices[vis_idx];
            return if (raw < self.entry_count) raw else null;
        }
        return if (vis_idx < self.entry_count) vis_idx else null;
    }

    pub fn visibleEntry(self: *const FilesApp, vis_idx: usize) ?*const FileEntry {
        if (self.isRecursiveSearchActive()) {
            return if (vis_idx < self.search_result_count) &self.search_results[vis_idx].entry else null;
        }
        const raw = self.visibleToRawIndex(vis_idx) orelse return null;
        return &self.entries[raw];
    }

    pub fn visibleEntryDir(self: *const FilesApp, vis_idx: usize) []const u8 {
        if (self.isRecursiveSearchActive() and vis_idx < self.search_result_count) {
            return self.search_results[vis_idx].dirPath();
        }
        return self.currentPath();
    }

    pub fn selectedEntry(self: *const FilesApp) ?*const FileEntry {
        if (self.entry_count == 0 or self.selected_entry_idx >= self.entry_count) return null;
        return &self.entries[self.selected_entry_idx];
    }

    pub fn setRowsPerPage(self: *FilesApp, n: usize) void {
        const clamped = @max(n, 1);
        if (self.rows_per_page != clamped) {
            self.rows_per_page = clamped;
            self.clampPage();
        }
    }

    pub fn pageCount(self: *const FilesApp) usize {
        return pageCountFor(self.visibleCount(), self.rows_per_page);
    }

    pub fn pageCountFor(total: usize, per_page: usize) usize {
        const step = @max(per_page, 1);
        if (total == 0) return 1;
        return (total + step - 1) / step;
    }

    pub fn movePageCount(self: *const FilesApp) usize {
        return pageCountFor(self.move_target_count, self.move_rows_per_page);
    }

    pub fn pageStartIndex(self: *const FilesApp, per_page: usize) usize {
        const step = @max(per_page, 1);
        const total_pages = pageCountFor(self.visibleCount(), step);
        const clamped_page = @min(self.page_index, total_pages - 1);
        return clamped_page * step;
    }

    pub fn consumeRefreshHint(self: *FilesApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }

    pub fn consumeExitRequest(self: *FilesApp) bool {
        const req = self.exit_requested;
        self.exit_requested = false;
        return req;
    }

    /// Convenience helper for external keyboards (`ui_gfx/keyboard.zig`) to submit text.
    pub fn submitTextInput(self: *FilesApp, text: []const u8) void {
        self.handleAction(.{ .text_input_set = text });
        self.handleAction(.text_input_confirm);
    }

    /// Convenience helper for external keyboards to cancel text entry.
    pub fn cancelTextInput(self: *FilesApp) void {
        self.handleAction(.text_input_cancel);
    }

    pub const page_settle_delay_ms: u32 = 400;

    pub fn tick(self: *FilesApp, dt_ms: u32) void {
        if (self.toast != .none and self.toast_ttl_ms > 0) {
            if (dt_ms >= self.toast_ttl_ms) {
                self.toast = .none;
                self.toast_ttl_ms = 0;
                self.toast_msg_len = 0;
                self.dirty_refresh = .fast_du;
            } else {
                self.toast_ttl_ms -= dt_ms;
            }
        }
        if (self.settle_gc16_ms > 0) {
            if (dt_ms >= self.settle_gc16_ms) {
                self.settle_gc16_ms = 0;
                self.dirty_refresh = .quality_gc16;
            } else {
                self.settle_gc16_ms -= dt_ms;
            }
        }
    }

    pub fn handleAction(self: *FilesApp, action: Action) void {
        features.handleAction(self, action);
    }

    pub fn showToast(self: *FilesApp, notice: ToastNotice) void {
        self.toast = notice;
        self.toast_msg_len = 0;
        self.toast_ttl_ms = if (notice == .none) 0 else default_toast_ttl_ms;
        self.dirty_refresh = .fast_du;
    }

    pub fn showCustomToast(self: *FilesApp, notice: ToastNotice, msg: []const u8) void {
        self.toast = notice;
        const n = @min(msg.len, self.toast_msg_buf.len);
        @memcpy(self.toast_msg_buf[0..n], msg[0..n]);
        self.toast_msg_len = @intCast(n);
        self.toast_ttl_ms = if (notice == .none) 0 else default_toast_ttl_ms;
        self.dirty_refresh = .fast_du;
    }

    pub fn clampPagePublic(self: *FilesApp) void {
        self.clampPage();
    }

    pub fn activateSelectedEntryPublic(self: *FilesApp) void {
        self.activateSelectedEntry();
    }

    pub fn navigateToPathPublic(self: *FilesApp, target: []const u8) void {
        self.navigateToPath(target);
    }

    fn clampPage(self: *FilesApp) void {
        const pages = self.pageCount();
        if (self.page_index >= pages) self.page_index = pages - 1;
    }

    fn setCurrentPath(self: *FilesApp, raw_path: []const u8) void {
        var norm_buf: [max_path_len]u8 = undefined;
        const norm = normalizePath(raw_path, &norm_buf);
        @memcpy(self.path_buf[0..norm.len], norm);
        self.path_len = @intCast(norm.len);
    }

    fn navigateToPath(self: *FilesApp, target: []const u8) void {
        var norm_buf: [max_path_len]u8 = undefined;
        const norm = normalizePath(target, &norm_buf);
        const list_fn = self.file_ops.list_dir orelse {
            self.sd_mounted = false;
            self.entry_count = 0;
            self.modal = .none;
            self.showToast(.sd_not_mounted);
            return;
        };

        // List straight into `self.entries` (no 5 KiB staging copy on the MCU stack);
        // on failure re-list the unchanged current directory.
        const count = list_fn(self.file_ops.ctx, norm, &self.entries) catch |err| {
            self.modal = .none;
            if (err == error.SdNotMounted) {
                self.sd_mounted = false;
                self.entry_count = 0;
            } else {
                self.entry_count = 0;
                self.refreshDir(false);
            }
            self.showToast(ToastNotice.fromFileError(err));
            return;
        };

        self.entry_count = @min(count, max_dir_entries);
        self.sd_mounted = true;
        self.setCurrentPath(norm);
        self.exitBulkMode();
        self.type_filter = .all;
        self.clearSearchState();
        features.refreshStorageAndDirCounts(self);
        self.sortEntries();
        features.rebuildVisibleView(self);
        self.page_index = 0;
        self.selected_entry_idx = 0;
        self.modal = .none;
        self.dirty_refresh = .quality_gc16;
    }

    pub fn refreshDir(self: *FilesApp, report_error_toast: bool) void {
        const list_fn = self.file_ops.list_dir orelse {
            self.sd_mounted = false;
            self.entry_count = 0;
            self.storage_valid = false;
            if (report_error_toast) self.showToast(.sd_not_mounted);
            return;
        };

        const count = list_fn(self.file_ops.ctx, self.currentPath(), &self.entries) catch |err| {
            if (err == error.SdNotMounted) {
                self.sd_mounted = false;
                self.entry_count = 0;
                self.storage_valid = false;
            }
            if (report_error_toast) self.showToast(ToastNotice.fromFileError(err));
            return;
        };

        self.entry_count = @min(count, max_dir_entries);
        self.sd_mounted = true;
        features.refreshStorageAndDirCounts(self);
        self.sortEntries();
        features.rebuildVisibleView(self);
        self.clampPage();
        if (self.selected_entry_idx >= self.entry_count) {
            self.selected_entry_idx = if (self.entry_count > 0) self.entry_count - 1 else 0;
        }
    }

    fn activateSelectedEntry(self: *FilesApp) void {
        const entry = self.selectedEntry() orelse return;
        if (entry.is_dir) {
            var next_buf: [max_path_len]u8 = undefined;
            self.navigateToPath(joinPath(self.currentPath(), entry.name(), &next_buf));
            return;
        }
        if (self.open_hook.open_fn) |open_fn| {
            var full_buf: [max_path_len]u8 = undefined;
            const full = joinPath(self.currentPath(), entry.name(), &full_buf);
            const ok = open_fn(self.open_hook.ctx, FileKind.fromEntryKind(entry.kind), full);
            self.showToast(if (ok) .opened else .cannot_open);
        } else {
            self.showToast(.cannot_open);
        }
    }

    pub fn handleOpError(self: *FilesApp, err: FileError, close_modal: bool) void {
        if (err == error.SdNotMounted) {
            self.sd_mounted = false;
            self.entry_count = 0;
            self.modal = .none;
            self.external_keyboard_active = false;
        } else if (close_modal) {
            self.modal = .none;
            self.external_keyboard_active = false;
        }
        self.showToast(ToastNotice.fromFileError(err));
    }

    fn sortEntries(self: *FilesApp) void {
        features.sortEntries(self);
    }
};

test "files defaults honestly without attached hooks: no fabricated entries, SD unmounted" {
    var app = FilesApp.init();
    app.onEnter();
    try std.testing.expect(!app.sd_mounted);
    try std.testing.expectEqual(@as(usize, 0), app.entry_count);
    try std.testing.expectEqualStrings("/", app.currentPath());
    try std.testing.expect(app.isAtRoot());

    app.handleAction(.open_new_folder);
    try std.testing.expectEqual(ToastNotice.sd_not_mounted, app.toast);
    try std.testing.expectEqualStrings("SD card not inserted", app.toast.label());
    try std.testing.expectEqual(ModalState.none, app.modal);
}

const MockFs = struct {
    const Node = struct {
        used: bool = false,
        dir_buf: [max_path_len]u8 = @splat(0),
        dir_len: u8 = 0,
        entry: FileEntry = .{},

        fn dir(self: *const Node) []const u8 {
            return self.dir_buf[0..self.dir_len];
        }
    };

    mounted: bool = true,
    read_only: bool = false,
    nodes: [64]Node = @splat(.{}),
    opened_count: u32 = 0,
    last_opened_kind: FileKind = .other,
    last_opened_path_buf: [max_path_len]u8 = @splat(0),
    last_opened_path_len: usize = 0,
    went_home_count: u32 = 0,
    kbd_requests: u32 = 0,
    external_kbd_accept: bool = false,

    fn add(self: *MockFs, dir_path: []const u8, entry: FileEntry) void {
        for (&self.nodes) |*n| {
            if (!n.used) {
                n.used = true;
                var nb: [max_path_len]u8 = undefined;
                const norm = normalizePath(dir_path, &nb);
                @memcpy(n.dir_buf[0..norm.len], norm);
                n.dir_len = @intCast(norm.len);
                n.entry = entry;
                return;
            }
        }
    }

    fn hasChildren(self: *const MockFs, folder_path: []const u8) bool {
        for (self.nodes) |n| {
            if (n.used and std.mem.eql(u8, n.dir(), folder_path)) return true;
        }
        return false;
    }

    fn hook(self: *MockFs) FileOpsHook {
        return .{
            .ctx = self,
            .list_dir = listDir,
            .rename = renameEntry,
            .move = moveEntry,
            .delete_entry = deleteEntry,
            .mkdir = makeDir,
            .rmdir = removeDir,
        };
    }

    fn openHook(self: *MockFs) OpenFileHook {
        return .{ .ctx = self, .open_fn = openFile };
    }

    fn homeHook(self: *MockFs) LaunchHomeHook {
        return .{ .ctx = self, .go_home = goHome };
    }

    fn kbdHook(self: *MockFs) TextInputHook {
        return .{ .ctx = self, .requestTextInput = requestKbd };
    }

    fn listDir(ctx: ?*anyopaque, dir_path: []const u8, out: []FileEntry) FileError!usize {
        const self: *MockFs = @ptrCast(@alignCast(ctx orelse return error.SdNotMounted));
        if (!self.mounted) return error.SdNotMounted;
        var count: usize = 0;
        for (self.nodes) |n| {
            if (n.used and std.mem.eql(u8, n.dir(), dir_path)) {
                if (count < out.len) {
                    out[count] = n.entry;
                    count += 1;
                }
            }
        }
        return count;
    }

    fn renameEntry(ctx: ?*anyopaque, dir_path: []const u8, old_name: []const u8, new_name: []const u8) FileError!void {
        const self: *MockFs = @ptrCast(@alignCast(ctx orelse return error.SdNotMounted));
        if (!self.mounted) return error.SdNotMounted;
        if (self.read_only) return error.ReadOnly;
        for (self.nodes) |n| {
            if (n.used and std.mem.eql(u8, n.dir(), dir_path) and std.mem.eql(u8, n.entry.name(), new_name)) {
                return error.NameExists;
            }
        }
        for (&self.nodes) |*n| {
            if (n.used and std.mem.eql(u8, n.dir(), dir_path) and std.mem.eql(u8, n.entry.name(), old_name)) {
                n.entry = FileEntry.init(new_name, n.entry.size_bytes, n.entry.is_dir);
                return;
            }
        }
        return error.NotFound;
    }

    fn moveEntry(ctx: ?*anyopaque, src_dir: []const u8, entry_name: []const u8, dst_dir: []const u8) FileError!void {
        const self: *MockFs = @ptrCast(@alignCast(ctx orelse return error.SdNotMounted));
        if (!self.mounted) return error.SdNotMounted;
        if (self.read_only) return error.ReadOnly;
        for (self.nodes) |n| {
            if (n.used and std.mem.eql(u8, n.dir(), dst_dir) and std.mem.eql(u8, n.entry.name(), entry_name)) {
                return error.NameExists;
            }
        }
        for (&self.nodes) |*n| {
            if (n.used and std.mem.eql(u8, n.dir(), src_dir) and std.mem.eql(u8, n.entry.name(), entry_name)) {
                @memcpy(n.dir_buf[0..dst_dir.len], dst_dir);
                n.dir_len = @intCast(dst_dir.len);
                return;
            }
        }
        return error.NotFound;
    }

    fn deleteEntry(ctx: ?*anyopaque, dir_path: []const u8, entry_name: []const u8, _: bool) FileError!void {
        const self: *MockFs = @ptrCast(@alignCast(ctx orelse return error.SdNotMounted));
        if (!self.mounted) return error.SdNotMounted;
        if (self.read_only) return error.ReadOnly;
        for (&self.nodes) |*n| {
            if (n.used and std.mem.eql(u8, n.dir(), dir_path) and std.mem.eql(u8, n.entry.name(), entry_name)) {
                n.used = false;
                return;
            }
        }
        return error.NotFound;
    }

    fn makeDir(ctx: ?*anyopaque, dir_path: []const u8, folder_name: []const u8) FileError!void {
        const self: *MockFs = @ptrCast(@alignCast(ctx orelse return error.SdNotMounted));
        if (!self.mounted) return error.SdNotMounted;
        if (self.read_only) return error.ReadOnly;
        for (self.nodes) |n| {
            if (n.used and std.mem.eql(u8, n.dir(), dir_path) and std.mem.eql(u8, n.entry.name(), folder_name)) {
                return error.NameExists;
            }
        }
        self.add(dir_path, FileEntry.init(folder_name, 0, true));
    }

    fn removeDir(ctx: ?*anyopaque, dir_path: []const u8, folder_name: []const u8) FileError!void {
        const self: *MockFs = @ptrCast(@alignCast(ctx orelse return error.SdNotMounted));
        if (!self.mounted) return error.SdNotMounted;
        if (self.read_only) return error.ReadOnly;
        var full_buf: [max_path_len]u8 = undefined;
        const full = joinPath(dir_path, folder_name, &full_buf);
        if (self.hasChildren(full)) return error.DirNotEmpty;
        return deleteEntry(ctx, dir_path, folder_name, true);
    }

    fn openFile(ctx: ?*anyopaque, kind: FileKind, path: []const u8) bool {
        const self: *MockFs = @ptrCast(@alignCast(ctx orelse return false));
        if (kind == .other) return false;
        self.opened_count += 1;
        self.last_opened_kind = kind;
        @memcpy(self.last_opened_path_buf[0..path.len], path);
        self.last_opened_path_len = path.len;
        return true;
    }

    fn goHome(ctx: ?*anyopaque) void {
        const self: *MockFs = @ptrCast(@alignCast(ctx orelse return));
        self.went_home_count += 1;
    }

    fn requestKbd(ctx: ?*anyopaque, _: TextInputPurpose, _: []const u8, _: usize) bool {
        const self: *MockFs = @ptrCast(@alignCast(ctx orelse return false));
        self.kbd_requests += 1;
        return self.external_kbd_accept;
    }
};

test "files classification, sorting, navigation, mkdir, rename, move, delete, and open routing" {
    var fs = MockFs{};
    fs.add("/", FileEntry.init("BOOKS", 0, true));
    fs.add("/", FileEntry.init("MUSIC", 0, true));
    fs.add("/", FileEntry.init("EMPTY_DIR", 0, true));
    fs.add("/", FileEntry.init("Dune.EPUB", 145_408, false));
    fs.add("/", FileEntry.init("KindOfBlue.FLAC", 42_000_000, false));
    fs.add("/", FileEntry.init("IMG_0001.PGM", 512_000, false));
    fs.add("/", FileEntry.init("Chess.FWAPP", 65_536, false));
    fs.add("/BOOKS", FileEntry.init("Alice.TXT", 12_288, false));

    var app: FilesApp = undefined;
    app.initInPlace();
    app.attachFileOps(fs.hook());
    app.attachOpenFileHook(fs.openHook());
    app.attachLaunchHomeHook(fs.homeHook());
    app.attachTextInputHook(fs.kbdHook());
    app.onEnter();

    try std.testing.expect(app.sd_mounted);
    try std.testing.expectEqual(@as(usize, 7), app.entry_count);
    // Directories sort first alphabetically.
    try std.testing.expectEqualStrings("BOOKS", app.entries[0].name());
    try std.testing.expectEqual(EntryKind.dir, app.entries[0].kind);
    try std.testing.expectEqual(EntryKind.app_pkg, app.entries[3].kind);
    try std.testing.expectEqual(EntryKind.book, app.entries[4].kind);
    try std.testing.expectEqual(EntryKind.image, app.entries[5].kind);
    try std.testing.expectEqual(EntryKind.audio, app.entries[6].kind);

    // Cycle sort -> Size (largest file first after dirs).
    app.handleAction(.cycle_sort);
    try std.testing.expectEqual(SortMode.size, app.sort_mode);
    try std.testing.expectEqualStrings("KindOfBlue.FLAC", app.entries[3].name());

    // Open FLAC -> routes to DAP via OpenFileHook.
    app.handleAction(.{ .activate_row = 3 });
    try std.testing.expectEqual(@as(u32, 1), fs.opened_count);
    try std.testing.expectEqual(FileKind.audio, fs.last_opened_kind);
    try std.testing.expectEqualStrings("/KindOfBlue.FLAC", fs.last_opened_path_buf[0..fs.last_opened_path_len]);
    try std.testing.expectEqual(ToastNotice.opened, app.toast);

    // Quick jump to /BOOKS and navigate back up.
    app.handleAction(.{ .quick_jump = .books });
    try std.testing.expectEqualStrings("/BOOKS", app.currentPath());
    try std.testing.expectEqual(@as(usize, 1), app.entry_count);
    app.handleAction(.navigate_up);
    try std.testing.expectEqualStrings("/", app.currentPath());

    // Create new folder via modal + duplicate name rejected with NAME EXISTS.
    app.handleAction(.open_new_folder);
    try std.testing.expectEqual(ModalState.text_input, app.modal);
    try std.testing.expectEqual(@as(u32, 1), fs.kbd_requests);
    app.submitTextInput("NOTES");
    try std.testing.expectEqual(ToastNotice.created, app.toast);
    try std.testing.expectEqual(@as(usize, 8), app.entry_count);

    app.handleAction(.open_new_folder);
    app.submitTextInput("NOTES");
    try std.testing.expectEqual(ToastNotice.name_exists, app.toast);
    app.cancelTextInput();

    // Attempt deleting non-empty BOOKS dir -> DIR NOT EMPTY.
    app.handleAction(.{ .set_sort = .name });
    app.handleAction(.{ .open_action_sheet = 0 }); // BOOKS
    try std.testing.expectEqual(ModalState.action_sheet, app.modal);
    app.handleAction(.action_sheet_delete);
    try std.testing.expectEqual(ModalState.delete_confirm, app.modal);
    app.handleAction(.delete_confirm);
    try std.testing.expectEqual(ToastNotice.dir_not_empty, app.toast);

    // Delete EMPTY_DIR -> DELETED.
    app.handleAction(.{ .open_action_sheet = 1 }); // EMPTY_DIR
    app.handleAction(.action_sheet_delete);
    app.handleAction(.delete_confirm);
    try std.testing.expectEqual(ToastNotice.deleted, app.toast);
    try std.testing.expectEqual(@as(usize, 7), app.entry_count);

    // Rename Chess.FWAPP -> Checkers.FWAPP.
    app.handleAction(.{ .open_action_sheet = 3 }); // Chess.FWAPP
    app.handleAction(.action_sheet_rename);
    try std.testing.expectEqualStrings("Chess.FWAPP", app.inputText());
    app.submitTextInput("Checkers.FWAPP");
    try std.testing.expectEqual(ToastNotice.renamed, app.toast);

    // Move Checkers.FWAPP to /APPS.
    app.handleAction(.{ .open_action_sheet = 3 });
    app.handleAction(.action_sheet_move);
    try std.testing.expectEqual(ModalState.move_picker, app.modal);
    app.handleAction(.{ .move_select_target = 4 });
    app.handleAction(.move_confirm);
    try std.testing.expectEqual(ToastNotice.moved, app.toast);
    app.handleAction(.{ .quick_jump = .apps });
    try std.testing.expectEqual(@as(usize, 1), app.entry_count);
    try std.testing.expectEqualStrings("Checkers.FWAPP", app.entries[0].name());

    // Open Info modal from Action Sheet and dismiss cleanly.
    app.handleAction(.{ .open_action_sheet = 0 });
    try std.testing.expectEqual(ModalState.action_sheet, app.modal);
    app.handleAction(.action_sheet_info);
    try std.testing.expectEqual(ModalState.info_sheet, app.modal);
    app.handleAction(.info_close);
    try std.testing.expectEqual(ModalState.none, app.modal);

    // Toast auto-dismisses on tick.
    app.tick(default_toast_ttl_ms);
    try std.testing.expectEqual(ToastNotice.none, app.toast);

    // Go home invokes LaunchHomeHook and sets exit request.
    app.handleAction(.go_home);
    try std.testing.expectEqual(@as(u32, 1), fs.went_home_count);
    try std.testing.expect(app.consumeExitRequest());
    try std.testing.expect(!app.consumeExitRequest());
}

test "files path normalization, validation, and size formatting" {
    var pb: [max_path_len]u8 = undefined;
    try std.testing.expectEqualStrings("/", normalizePath("", &pb));
    try std.testing.expectEqualStrings("/BOOKS", normalizePath("///BOOKS/", &pb));
    try std.testing.expectEqualStrings("/DCIM", normalizePath("/DCIM/RA8CAM/..", &pb));
    try std.testing.expectEqualStrings("/", parentPath("/BOOKS", &pb));
    try std.testing.expectEqualStrings("/DCIM", parentPath("/DCIM/RA8CAM", &pb));

    try std.testing.expect(isValidEntryName("Read_Me-01.txt"));
    try std.testing.expect(!isValidEntryName(""));
    try std.testing.expect(!isValidEntryName("."));
    try std.testing.expect(!isValidEntryName(".."));
    try std.testing.expect(!isValidEntryName("bad/name"));

    var sb: [24]u8 = undefined;
    try std.testing.expectEqualStrings("DIR", formatSize(&sb, 0, true));
    try std.testing.expectEqualStrings("512 B", formatSize(&sb, 512, false));
    try std.testing.expectEqualStrings("142 KiB", formatSize(&sb, 142 * 1024, false));
    try std.testing.expectEqualStrings("2.5 MiB", formatSize(&sb, 2_621_440, false));
}

const MockOptimizer = struct {
    calls: u32 = 0,
    last_path_buf: [max_path_len]u8 = @splat(0),
    last_path_len: usize = 0,
    next_error: ?OptimizeError = null,
    report: OptimizeReport = .{
        .saved_bytes = 600_000,
        .original_bytes = 1_000_000,
        .optimized_bytes = 400_000,
        .pages = 120,
    },

    fn hook(self: *MockOptimizer) OptimizeFileHook {
        return .{ .ctx = self, .optimize_fn = run };
    }

    fn run(ctx: ?*anyopaque, abs_path: []const u8) OptimizeError!OptimizeReport {
        const self: *MockOptimizer = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        const n = @min(abs_path.len, self.last_path_buf.len);
        @memcpy(self.last_path_buf[0..n], abs_path[0..n]);
        self.last_path_len = n;
        if (self.next_error) |err| return err;
        return self.report;
    }
};

test "files bulk selection, bulk move, and bulk delete confirm/cancel" {
    var fs = MockFs{};
    fs.add("/", FileEntry.init("BOOKS", 0, true));
    fs.add("/", FileEntry.init("Dune.EPUB", 1_000_000, false));
    fs.add("/", FileEntry.init("Manga.CBZ", 2_000_000, false));
    fs.add("/", FileEntry.init("Notes.TXT", 4_096, false));
    fs.add("/", FileEntry.init("Song.FLAC", 8_000_000, false));

    var app: FilesApp = undefined;
    app.initInPlace();
    app.attachFileOps(fs.hook());
    app.onEnter();

    try std.testing.expect(!app.bulk_mode);
    app.enterBulkMode();
    try std.testing.expect(app.bulk_mode);
    try std.testing.expectEqual(@as(usize, 0), app.selectedCount());

    // Toggle indices, selectAll, clearSelection, selectedCount.
    app.toggleSelectIndex(1); // Dune.EPUB
    app.toggleSelectIndex(2); // Manga.CBZ
    try std.testing.expectEqual(@as(usize, 2), app.selectedCount());
    try std.testing.expectEqual(@as(usize, 2), app.selectedOptimizableCount());
    app.toggleSelectIndex(1);
    try std.testing.expectEqual(@as(usize, 1), app.selectedCount());

    app.selectAll();
    try std.testing.expectEqual(@as(usize, 5), app.selectedCount());
    try std.testing.expectEqual(@as(usize, 2), app.selectedOptimizableCount());
    app.clearSelection();
    try std.testing.expectEqual(@as(usize, 0), app.selectedCount());

    // Bulk Move two files into /BOOKS.
    app.toggleSelectIndex(1); // Dune.EPUB
    app.toggleSelectIndex(3); // Notes.TXT
    app.startBulkMove();
    try std.testing.expectEqual(ModalState.move_picker, app.modal);
    try std.testing.expect(app.bulk_move_pending);
    // Select target "/BOOKS"
    var books_idx: usize = 0;
    for (app.move_targets[0..app.move_target_count], 0..) |*mt, idx| {
        if (std.mem.eql(u8, mt.path(), "/BOOKS")) {
            books_idx = idx;
            break;
        }
    }
    app.handleAction(.{ .move_select_target = books_idx });
    app.handleAction(.move_confirm);
    try std.testing.expectEqual(ModalState.none, app.modal);
    try std.testing.expect(!app.bulk_mode);
    try std.testing.expectEqualStrings("Moved 2 items", app.toastText());
    try std.testing.expectEqual(@as(usize, 3), app.entry_count);

    // Bulk Delete: cancel keeps files intact, confirm deletes selected items.
    app.enterBulkMode();
    app.toggleSelectIndex(1); // Manga.CBZ
    app.toggleSelectIndex(2); // Song.FLAC
    app.startBulkDelete();
    try std.testing.expectEqual(ModalState.delete_confirm, app.modal);
    try std.testing.expect(app.bulk_delete_pending);
    app.handleAction(.delete_cancel);
    try std.testing.expectEqual(ModalState.none, app.modal);
    try std.testing.expectEqual(@as(usize, 3), app.entry_count);

    app.startBulkDelete();
    try std.testing.expectEqual(ModalState.delete_confirm, app.modal);
    app.confirmBulkDelete();
    try std.testing.expectEqual(ModalState.none, app.modal);
    try std.testing.expect(!app.bulk_mode);
    try std.testing.expectEqualStrings("Deleted 2 items", app.toastText());
    try std.testing.expectEqual(@as(usize, 1), app.entry_count);
}

test "files single and bulk optimize enforce confirm-before-execute, error toasts, and non-optimizable rejection" {
    var fs = MockFs{};
    fs.add("/", FileEntry.init("BOOKS", 0, true));
    fs.add("/", FileEntry.init("Dune.EPUB", 1_000_000, false));
    fs.add("/", FileEntry.init("Manga.CBZ", 2_000_000, false));
    fs.add("/", FileEntry.init("Notes.TXT", 4_096, false));

    var opt = MockOptimizer{};
    var app: FilesApp = undefined;
    app.initInPlace();
    app.attachFileOps(fs.hook());
    app.setOptimizeHook(opt.hook());
    app.onEnter();

    // Direct confirmOptimize without modal open NEVER executes hook.
    app.confirmOptimize();
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    // Non-optimizable file (.TXT) and folder reject optimize cleanly.
    app.handleAction(.{ .open_action_sheet = 0 }); // BOOKS (dir)
    try std.testing.expect(!app.isSelectedEntryOptimizable());
    app.handleAction(.action_sheet_optimize);
    try std.testing.expectEqual(ModalState.none, app.modal);
    try std.testing.expectEqualStrings("No EPUB/CBZ selected", app.toastText());
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    app.handleAction(.{ .open_action_sheet = 3 }); // Notes.TXT
    try std.testing.expect(!app.isSelectedEntryOptimizable());
    app.handleAction(.action_sheet_optimize);
    try std.testing.expectEqual(ModalState.none, app.modal);
    try std.testing.expectEqualStrings("No EPUB/CBZ selected", app.toastText());
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    // Single optimize on Dune.EPUB: tapping Optimize opens modal ONLY, never runs before confirm.
    app.handleAction(.{ .open_action_sheet = 1 }); // Dune.EPUB
    try std.testing.expect(app.isSelectedEntryOptimizable());
    app.handleAction(.action_sheet_optimize);
    try std.testing.expectEqual(ModalState.optimize_confirm, app.modal);
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    // Cancel closes modal with zero optimize executions.
    app.handleAction(.optimize_cancel);
    try std.testing.expectEqual(ModalState.none, app.modal);
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    // Confirm executes hook once and reports exact savings %.
    app.handleAction(.{ .open_action_sheet = 1 });
    app.handleAction(.action_sheet_optimize);
    try std.testing.expectEqual(ModalState.optimize_confirm, app.modal);
    app.confirmOptimize();
    try std.testing.expectEqual(ModalState.none, app.modal);
    try std.testing.expectEqual(@as(u32, 1), opt.calls);
    try std.testing.expectEqualStrings("/Dune.EPUB", opt.last_path_buf[0..opt.last_path_len]);
    try std.testing.expectEqualStrings("Optimized: saved 60%", app.toastText());

    // Error preservation toasts: LowSpace, VerificationFailed, BackendUnavailable, and unbound hook.
    const err_cases = [_]struct { err: OptimizeError, toast: []const u8 }{
        .{ .err = error.LowSpace, .toast = "Low space: original kept" },
        .{ .err = error.VerificationFailed, .toast = "Verify failed: original kept" },
        .{ .err = error.BackendUnavailable, .toast = "Optimize unavailable" },
    };
    for (err_cases) |ec| {
        opt.next_error = ec.err;
        app.handleAction(.{ .open_action_sheet = 2 }); // Manga.CBZ
        app.handleAction(.action_sheet_optimize);
        try std.testing.expectEqual(ModalState.optimize_confirm, app.modal);
        app.confirmOptimize();
        try std.testing.expectEqualStrings(ec.toast, app.toastText());
        try std.testing.expectEqual(@as(usize, 4), app.entry_count);
    }

    // Unbound optimize hook reports "Optimize unavailable" safely.
    app.setOptimizeHook(null);
    app.handleAction(.{ .open_action_sheet = 2 });
    app.handleAction(.action_sheet_optimize);
    app.confirmOptimize();
    try std.testing.expectEqualStrings("Optimize unavailable", app.toastText());

    // Bulk optimize: non-optimizable selection rejected; mixed selection optimizes only EPUB/CBZ after confirm.
    opt.next_error = null;
    opt.calls = 0;
    app.setOptimizeHook(opt.hook());
    app.enterBulkMode();
    app.toggleSelectIndex(0); // BOOKS
    app.toggleSelectIndex(3); // Notes.TXT
    app.startBulkOptimize();
    try std.testing.expectEqual(ModalState.none, app.modal);
    try std.testing.expectEqualStrings("No EPUB/CBZ selected", app.toastText());
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    app.toggleSelectIndex(1); // Dune.EPUB
    app.toggleSelectIndex(2); // Manga.CBZ
    app.startBulkOptimize();
    try std.testing.expectEqual(ModalState.optimize_confirm, app.modal);
    try std.testing.expect(app.optimize_bulk_pending);
    try std.testing.expectEqual(@as(u32, 0), opt.calls);

    app.confirmOptimize();
    try std.testing.expectEqual(ModalState.none, app.modal);
    try std.testing.expect(!app.bulk_mode);
    try std.testing.expectEqual(@as(u32, 2), opt.calls);
    try std.testing.expectEqualStrings("Optimized: saved 60%", app.toastText());
}

test "files pagination uses fast_du with 400ms GC16 settle, supports +/-5 page jump, 512 entries, and DiskFull toast" {
    try std.testing.expect(max_dir_entries >= 512);
    try std.testing.expectEqual(ToastNotice.disk_full, ToastNotice.fromFileError(error.DiskFull));
    try std.testing.expectEqualStrings("SD card is full", ToastNotice.disk_full.label());
    try std.testing.expectEqual(EntryKind.book, EntryKind.classify("scan.djvu", false));

    var app = FilesApp.init();
    app.sd_mounted = true;
    app.rows_per_page = 10;
    app.entry_count = 120; // 12 pages
    for (0..app.entry_count) |i| {
        app.entries[i] = FileEntry.init("BOOK.EPUB", 1024, false);
    }
    app.dirty_refresh = .none;

    app.handleAction(.next_page);
    try std.testing.expectEqual(@as(usize, 1), app.page_index);
    try std.testing.expectEqual(RefreshHint.fast_du, app.dirty_refresh);
    try std.testing.expectEqual(FilesApp.page_settle_delay_ms, app.settle_gc16_ms);

    app.dirty_refresh = .none;
    app.tick(200);
    try std.testing.expectEqual(RefreshHint.none, app.dirty_refresh);
    app.tick(200);
    try std.testing.expectEqual(RefreshHint.quality_gc16, app.dirty_refresh);

    app.dirty_refresh = .none;
    app.handleAction(.{ .jump_pages = 5 });
    try std.testing.expectEqual(@as(usize, 6), app.page_index);
    try std.testing.expectEqual(RefreshHint.fast_du, app.dirty_refresh);

    app.handleAction(.{ .jump_pages = -5 });
    try std.testing.expectEqual(@as(usize, 1), app.page_index);
}

test "files sort direction (Name/Size/Type/Date asc/desc), type filters, recursive search, timestamps, and dir counts" {
    const ExtraFs = struct {
        copied_n: u32 = 0,
        moved_n: u32 = 0,
        rmdir_rec_n: u32 = 0,
        last_dst_name_buf: [max_name_len]u8 = @splat(0),
        last_dst_name_len: usize = 0,
        last_opened_buf: [max_path_len]u8 = @splat(0),
        last_opened_len: usize = 0,

        fn listDir(_: ?*anyopaque, dir_path: []const u8, out: []FileEntry) FileError!usize {
            const d1: u16 = ((2025 - 1980) << 9) | (1 << 5) | 10;
            const d2: u16 = ((2026 - 1980) << 9) | (4 << 5) | 12;
            if (std.mem.eql(u8, dir_path, "/")) {
                out[0] = FileEntry.initWithMeta("BOOKS", 0, true, null, d1, 0);
                out[1] = FileEntry.initWithMeta("zeta.epub", 500, false, null, d1, 0);
                out[2] = FileEntry.initWithMeta("alpha.flac", 9000, false, null, d2, (14 << 11) | (30 << 5));
                out[3] = FileEntry.initWithMeta("mid.jpg", 2000, false, null, d2, 0);
                return 4;
            }
            if (std.mem.eql(u8, dir_path, "/BOOKS")) {
                out[0] = FileEntry.initWithMeta("hidden_dune.epub", 4096, false, null, d2, 0);
                return 1;
            }
            return 0;
        }
        fn countDir(_: ?*anyopaque, dir_path: []const u8) FileError!u16 {
            return if (std.mem.eql(u8, dir_path, "/BOOKS")) 1 else 0;
        }
        fn storageSpace(_: ?*anyopaque) FileError!StorageSpace {
            return .{ .free_bytes = 18 * 1024 * 1024 * 1024, .total_bytes = 64 * 1024 * 1024 * 1024 };
        }
        fn copyEntry(ctx: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, dst_name: []const u8) FileError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.copied_n += 1;
            const n = @min(dst_name.len, self.last_dst_name_buf.len);
            @memcpy(self.last_dst_name_buf[0..n], dst_name[0..n]);
            self.last_dst_name_len = n;
        }
        fn moveEntry(ctx: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8) FileError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.moved_n += 1;
        }
        fn renameEntry(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8) FileError!void {}
        fn rmdirRec(ctx: ?*anyopaque, _: []const u8, _: []const u8) FileError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.rmdir_rec_n += 1;
        }
        fn openFile(ctx: ?*anyopaque, _: FileKind, path: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const n = @min(path.len, self.last_opened_buf.len);
            @memcpy(self.last_opened_buf[0..n], path[0..n]);
            self.last_opened_len = n;
            return true;
        }
    };

    var fs = ExtraFs{};
    var app: FilesApp = undefined;
    app.initInPlace();
    app.attachFileOps(.{
        .ctx = &fs,
        .list_dir = ExtraFs.listDir,
        .count_dir = ExtraFs.countDir,
        .storage_space = ExtraFs.storageSpace,
        .copy_entry = ExtraFs.copyEntry,
        .move = ExtraFs.moveEntry,
        .rename = ExtraFs.renameEntry,
        .rmdir_recursive = ExtraFs.rmdirRec,
    });
    app.attachOpenFileHook(.{ .ctx = &fs, .open_fn = ExtraFs.openFile });
    app.onEnter();

    // Folder item count cached & SD storage space populated.
    try std.testing.expectEqual(@as(?u16, 1), app.entries[0].item_count);
    try std.testing.expect(app.storage_valid);
    var sp_buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("18.0 GiB free / 64.0 GiB", formatStorageSpace(&sp_buf, app.storage_free_bytes, app.storage_total_bytes));
    var dt_buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("2026-04-12 14:30", formatModDateTime(&dt_buf, app.entries[1].mod_date, app.entries[1].mod_time));

    // Name asc -> Name desc reverses file order while keeping dirs first.
    try std.testing.expectEqualStrings("alpha.flac", app.entries[1].name());
    try std.testing.expectEqualStrings("Sort: Name ^", app.sort_mode.pillLabelWithDir(app.sort_asc));
    app.handleAction(.toggle_sort_dir);
    try std.testing.expectEqualStrings("Sort: Name v", app.sort_mode.pillLabelWithDir(app.sort_asc));
    try std.testing.expectEqualStrings("BOOKS", app.entries[0].name());
    try std.testing.expectEqualStrings("zeta.epub", app.entries[1].name());

    // Date sort puts newest file first by default.
    app.handleAction(.{ .set_sort = .date });
    try std.testing.expect(!app.sort_asc);
    try std.testing.expectEqualStrings("alpha.flac", app.entries[1].name());

    // In-folder type filter chips filter visible view without mutating entry_count.
    app.handleAction(.{ .set_type_filter = .books });
    try std.testing.expectEqual(@as(usize, 1), app.visibleCount());
    try std.testing.expectEqualStrings("zeta.epub", app.visibleEntry(0).?.name());
    app.handleAction(.{ .set_type_filter = .all });
    try std.testing.expectEqual(@as(usize, 4), app.visibleCount());

    // Recursive SD search finds nested /BOOKS/hidden_dune.epub and opens its full nested path.
    app.handleAction(.{ .set_search_query = "hidden_dune" });
    try std.testing.expectEqual(@as(usize, 0), app.visibleCount());
    app.handleAction(.toggle_search_recursive);
    try std.testing.expectEqual(@as(usize, 1), app.visibleCount());
    try std.testing.expectEqualStrings("/BOOKS", app.visibleEntryDir(0));
    app.handleAction(.{ .activate_row = 0 });
    try std.testing.expectEqualStrings("/BOOKS/hidden_dune.epub", fs.last_opened_buf[0..fs.last_opened_len]);
    app.handleAction(.clear_search);

    // Same-folder Copy + Paste auto-suffixes `_copy`, and clipboard persists after copy-paste.
    app.handleAction(.{ .open_action_sheet = 1 }); // alpha.flac
    app.handleAction(.action_sheet_copy);
    try std.testing.expect(app.clipboard.isActive());
    app.handleAction(.clipboard_paste);
    try std.testing.expectEqual(@as(u32, 1), fs.copied_n);
    try std.testing.expectEqualStrings("alpha_copy.flac", fs.last_dst_name_buf[0..fs.last_dst_name_len]);
    try std.testing.expect(app.clipboard.isActive());

    // Cut persists across navigation to /BOOKS, executes move on paste, then clears clipboard.
    app.handleAction(.{ .open_action_sheet = 1 });
    app.handleAction(.action_sheet_cut);
    app.handleAction(.{ .quick_jump = .books });
    try std.testing.expect(app.clipboard.isActive());
    app.handleAction(.clipboard_paste);
    try std.testing.expectEqual(@as(u32, 1), fs.moved_n);
    try std.testing.expect(!app.clipboard.isActive());

    // Keep-original optimize fallback uses copy_entry + optimize_fn + rename even without optimize_keep_fn.
    var opt = MockOptimizer{};
    app.setOptimizeHook(opt.hook());
    app.handleAction(.{ .open_action_sheet = 0 }); // hidden_dune.epub
    app.handleAction(.action_sheet_optimize);
    app.handleAction(.optimize_toggle_keep_original);
    try std.testing.expect(app.optimize_keep_original);
    app.confirmOptimize();
    try std.testing.expectEqual(@as(u32, 1), opt.calls);
    try std.testing.expectEqual(@as(u32, 2), fs.copied_n);
    try std.testing.expectEqualStrings("Saved .RBOOK (original kept)", app.toastText());
}
