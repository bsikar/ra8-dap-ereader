//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap search (instant in-folder filter + bounded recursive SD search),
//! in-folder file-type filtering, persistent Cut/Copy/Paste clipboard, and
//! non-blocking folder item count / SD storage space helpers for Files Explorer.

const std = @import("std");
const hooks = @import("root.zig");
const files_app = @import("app.zig");
const bulk = @import("bulk.zig");

const FilesApp = files_app.FilesApp;
const FileEntry = hooks.FileEntry;
const FileError = hooks.FileError;
const ToastNotice = files_app.ToastNotice;
const max_name_len = hooks.max_name_len;
const max_path_len = hooks.max_path_len;

pub const max_search_results: usize = 16;
pub const max_clipboard_items: usize = 8;
pub const max_inline_dir_counts: usize = 16;
pub const max_recursive_search_dirs: usize = 32;
pub const max_recursive_search_depth: usize = 8;

pub const TypeFilter = enum(u8) {
    all,
    dirs,
    books,
    audio,
    images,
    apps,

    pub const all_filters = [_]TypeFilter{ .all, .dirs, .books, .audio, .images, .apps };

    pub fn label(self: TypeFilter) []const u8 {
        return switch (self) {
            .all => "All",
            .dirs => "Dirs",
            .books => "Books",
            .audio => "Audio",
            .images => "Photos",
            .apps => "Apps",
        };
    }

    pub fn matches(self: TypeFilter, entry: *const FileEntry) bool {
        return switch (self) {
            .all => true,
            .dirs => entry.is_dir,
            .books => !entry.is_dir and entry.kind == .book,
            .audio => !entry.is_dir and entry.kind == .audio,
            .images => !entry.is_dir and entry.kind == .image,
            .apps => !entry.is_dir and entry.kind == .app_pkg,
        };
    }
};

pub const SearchResult = struct {
    entry: FileEntry = .{},
    dir_buf: [max_path_len]u8 = @splat(0),
    dir_len: u8 = 0,

    pub fn dirPath(self: *const SearchResult) []const u8 {
        return self.dir_buf[0..self.dir_len];
    }
};

pub const ClipboardOp = enum(u8) {
    none,
    copy,
    cut,
};

pub const ClipboardItem = struct {
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    is_dir: bool = false,

    pub fn name(self: *const ClipboardItem) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const ClipboardState = struct {
    op: ClipboardOp = .none,
    src_dir_buf: [max_path_len]u8 = @splat(0),
    src_dir_len: u8 = 0,
    items: [max_clipboard_items]ClipboardItem = @splat(.{}),
    count: usize = 0,

    pub fn isActive(self: *const ClipboardState) bool {
        return self.op != .none and self.count > 0;
    }

    pub fn srcDir(self: *const ClipboardState) []const u8 {
        return self.src_dir_buf[0..self.src_dir_len];
    }

    pub fn clear(self: *ClipboardState) void {
        self.op = .none;
        self.src_dir_len = 0;
        self.count = 0;
    }
};

/// Recomputes either the bounded recursive SD search list or the in-folder
/// filtered index table, then clamps `page_index`.
pub fn rebuildVisibleView(self: *FilesApp) void {
    if (self.isRecursiveSearchActive()) {
        runRecursiveSearch(self);
        self.clampPagePublic();
        return;
    }
    self.search_result_count = 0;
    var count: usize = 0;
    const query = self.searchQuery();
    for (self.entries[0..self.entry_count], 0..) |*e, idx| {
        if (!self.type_filter.matches(e)) continue;
        if (query.len > 0 and !hooks.containsIgnoreCase(e.name(), query)) continue;
        if (count < self.filtered_indices.len) {
            self.filtered_indices[count] = @intCast(idx);
            count += 1;
        }
    }
    self.filtered_count = count;
    self.clampPagePublic();
}

const WalkDir = struct {
    path_buf: [max_path_len]u8 = @splat(0),
    path_len: u8 = 0,
    depth: u8 = 0,

    fn path(self: *const WalkDir) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

noinline fn runRecursiveSearch(self: *FilesApp) void {
    self.search_result_count = 0;
    const query = self.searchQuery();
    if (query.len == 0) return;
    const list_fn = self.file_ops.list_dir orelse return;

    // Iterative bounded BFS from "/" so recursive SD search never overflows stack.
    var queue: [max_recursive_search_dirs]WalkDir = @splat(.{});
    queue[0].path_buf[0] = '/';
    queue[0].path_len = 1;
    queue[0].depth = 0;
    var q_head: usize = 0;
    var q_tail: usize = 1;

    while (q_head < q_tail and self.search_result_count < max_search_results) : (q_head += 1) {
        const cur = queue[q_head];
        const cur_path = cur.path();
        const got_n = list_fn(self.file_ops.ctx, cur_path, &self.search_scan_buf) catch continue;
        const n = @min(got_n, self.search_scan_buf.len);
        for (self.search_scan_buf[0..n]) |*e| {
            if (hooks.containsIgnoreCase(e.name(), query) and self.search_result_count < max_search_results) {
                var res = SearchResult{ .entry = e.* };
                @memcpy(res.dir_buf[0..cur_path.len], cur_path);
                res.dir_len = @intCast(cur_path.len);
                self.search_results[self.search_result_count] = res;
                self.search_result_count += 1;
            }
            if (e.is_dir and cur.depth + 1 < max_recursive_search_depth and q_tail < max_recursive_search_dirs) {
                var child_buf: [max_path_len]u8 = undefined;
                const child_p = hooks.joinPath(cur_path, e.name(), &child_buf);
                var next_d = WalkDir{ .depth = cur.depth + 1 };
                @memcpy(next_d.path_buf[0..child_p.len], child_p);
                next_d.path_len = @intCast(child_p.len);
                queue[q_tail] = next_d;
                q_tail += 1;
            }
        }
    }
}

/// Refreshes SD free/total storage capacity and caches directory child counts
/// for up to `max_inline_dir_counts` folders without blocking the UI thread.
pub fn refreshStorageAndDirCounts(self: *FilesApp) void {
    if (self.file_ops.storage_space) |sp_fn| {
        if (sp_fn(self.file_ops.ctx)) |sp| {
            self.storage_free_bytes = sp.free_bytes;
            self.storage_total_bytes = sp.total_bytes;
            self.storage_valid = sp.total_bytes > 0;
        } else |_| {
            self.storage_valid = false;
        }
    }
    const count_fn = self.file_ops.count_dir orelse return;
    var counted: usize = 0;
    for (self.entries[0..self.entry_count]) |*e| {
        if (!e.is_dir or e.item_count != null) continue;
        if (counted >= max_inline_dir_counts) break;
        var child_buf: [max_path_len]u8 = undefined;
        const child_p = hooks.joinPath(self.currentPath(), e.name(), &child_buf);
        if (count_fn(self.file_ops.ctx, child_p)) |cnt| {
            e.item_count = cnt;
        } else |_| {}
        counted += 1;
    }
}

pub fn clipboardLoadSelected(self: *FilesApp, op: ClipboardOp, is_bulk: bool) void {
    self.clipboard.clear();
    const cur = self.currentPath();
    @memcpy(self.clipboard.src_dir_buf[0..cur.len], cur);
    self.clipboard.src_dir_len = @intCast(cur.len);

    if (is_bulk) {
        for (0..self.entry_count) |i| {
            if (!self.selected_flags[i]) continue;
            if (self.clipboard.count >= max_clipboard_items) break;
            appendClipboardEntry(&self.clipboard, &self.entries[i]);
        }
        if (self.clipboard.count == 0) {
            self.showCustomToast(.bulk_empty, "No items selected");
            return;
        }
        self.clipboard.op = op;
        self.exitBulkMode();
    } else {
        const entry = self.selectedEntry() orelse {
            self.modal = .none;
            return;
        };
        appendClipboardEntry(&self.clipboard, entry);
        self.clipboard.op = op;
        self.modal = .none;
    }

    var buf: [48]u8 = undefined;
    const verb = if (op == .cut) "Cut" else "Copied";
    const msg = if (self.clipboard.count == 1)
        std.fmt.bufPrint(&buf, "{s} 1 item", .{verb}) catch verb
    else
        std.fmt.bufPrint(&buf, "{s} {d} items", .{ verb, self.clipboard.count }) catch verb;
    self.showCustomToast(if (op == .cut) .cut else .copied, msg);
    self.dirty_refresh = .fast_du;
}

fn appendClipboardEntry(cb: *ClipboardState, e: *const FileEntry) void {
    if (cb.count >= max_clipboard_items) return;
    var it = ClipboardItem{ .is_dir = e.is_dir, .name_len = e.name_len };
    @memcpy(it.name_buf[0..e.name_len], e.name());
    cb.items[cb.count] = it;
    cb.count += 1;
}

/// Builds a non-colliding copy filename (`name_copy.ext` or `name_copy2.ext`).
pub fn buildCopyName(orig: []const u8, attempt: usize, out: *[max_name_len]u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, orig, '.');
    const has_ext = dot != null and dot.? > 0 and dot.? + 1 < orig.len;
    const stem = if (has_ext) orig[0..dot.?] else orig;
    const ext = if (has_ext) orig[dot.?..] else "";

    var suf_buf: [16]u8 = undefined;
    const suf = if (attempt <= 1)
        "_copy"
    else
        std.fmt.bufPrint(&suf_buf, "_copy{d}", .{attempt}) catch "_copy";

    const max_stem = max_name_len -| (suf.len +| ext.len);
    const s_len = @min(stem.len, max_stem);
    var pos: usize = 0;
    @memcpy(out[pos .. pos + s_len], stem[0..s_len]);
    pos += s_len;
    const suf_n = @min(suf.len, max_name_len -| pos);
    @memcpy(out[pos .. pos + suf_n], suf[0..suf_n]);
    pos += suf_n;
    const ext_n = @min(ext.len, max_name_len -| pos);
    @memcpy(out[pos .. pos + ext_n], ext[0..ext_n]);
    pos += ext_n;
    return out[0..pos];
}

pub fn clipboardPaste(self: *FilesApp) void {
    if (!self.clipboard.isActive()) {
        self.showToast(.clipboard_empty);
        return;
    }
    if (!self.sd_mounted) {
        self.showToast(.sd_not_mounted);
        return;
    }

    var src_copy: [max_path_len]u8 = undefined;
    const src_raw = self.clipboard.srcDir();
    @memcpy(src_copy[0..src_raw.len], src_raw);
    const src_dir = src_copy[0..src_raw.len];
    const dst_dir = self.currentPath();
    const same_dir = std.mem.eql(u8, src_dir, dst_dir);

    if (self.clipboard.op == .cut) {
        if (same_dir) {
            self.clipboard.clear();
            self.showCustomToast(.moved, "Already in folder");
            return;
        }
        const move_fn = self.file_ops.move orelse {
            self.handleOpError(error.SdNotMounted, false);
            return;
        };
        var ok_n: usize = 0;
        var skip_n: usize = 0;
        var last_err: FileError = error.IoFailed;
        for (self.clipboard.items[0..self.clipboard.count]) |*it| {
            if (it.is_dir) {
                var dp_buf: [max_path_len]u8 = undefined;
                const dir_p = hooks.joinPath(src_dir, it.name(), &dp_buf);
                if (bulk.isSameOrChildPath(dst_dir, dir_p)) {
                    skip_n += 1;
                    last_err = error.InvalidName;
                    continue;
                }
            }
            move_fn(self.file_ops.ctx, src_dir, it.name(), dst_dir) catch |err| {
                if (err == error.SdNotMounted) {
                    self.clipboard.clear();
                    self.handleOpError(error.SdNotMounted, true);
                    return;
                }
                skip_n += 1;
                last_err = err;
                continue;
            };
            ok_n += 1;
        }
        self.clipboard.clear();
        self.refreshDir(false);
        self.dirty_refresh = .quality_gc16;
        emitPasteToast(self, true, ok_n, skip_n, last_err);
        return;
    }

    // Copy paste
    const copy_fn = self.file_ops.copy_entry orelse {
        self.showToast(.unsupported);
        return;
    };
    var ok_n: usize = 0;
    var skip_n: usize = 0;
    var last_err: FileError = error.IoFailed;
    for (self.clipboard.items[0..self.clipboard.count]) |*it| {
        if (it.is_dir) {
            skip_n += 1;
            last_err = error.Unsupported;
            continue;
        }
        var dst_name_buf: [max_name_len]u8 = undefined;
        var attempt: usize = if (same_dir) 1 else 0;
        var copied = false;
        while (attempt <= 4) : (attempt += 1) {
            const target_nm = if (attempt == 0) it.name() else buildCopyName(it.name(), attempt, &dst_name_buf);
            if (copy_fn(self.file_ops.ctx, src_dir, it.name(), dst_dir, target_nm)) |_| {
                copied = true;
                break;
            } else |err| {
                if (err == error.SdNotMounted) {
                    self.handleOpError(error.SdNotMounted, true);
                    return;
                }
                if (err == error.NameExists and attempt < 4) continue;
                last_err = err;
                break;
            }
        }
        if (copied) ok_n += 1 else skip_n += 1;
    }
    self.refreshDir(false);
    self.dirty_refresh = .quality_gc16;
    emitPasteToast(self, false, ok_n, skip_n, last_err);
}

fn emitPasteToast(self: *FilesApp, is_cut: bool, ok_n: usize, skip_n: usize, last_err: FileError) void {
    var buf: [64]u8 = undefined;
    const notice: ToastNotice = if (is_cut) .moved else .pasted;
    const verb = if (is_cut) "Moved" else "Copied";
    if (ok_n > 0 and skip_n == 0) {
        const msg = if (ok_n == 1)
            std.fmt.bufPrint(&buf, "{s} 1 item", .{verb}) catch verb
        else
            std.fmt.bufPrint(&buf, "{s} {d} items", .{ verb, ok_n }) catch verb;
        self.showCustomToast(notice, msg);
    } else if (ok_n > 0 and skip_n > 0) {
        const msg = std.fmt.bufPrint(&buf, "{s} {d}, {d} skipped", .{ verb, ok_n, skip_n }) catch verb;
        self.showCustomToast(notice, msg);
    } else if (skip_n > 0) {
        self.showToast(ToastNotice.fromFileError(last_err));
    } else {
        self.showToast(.clipboard_empty);
    }
}

pub fn sortEntries(self: *FilesApp) void {
    if (self.entry_count <= 1) return;
    const slice = self.entries[0..self.entry_count];
    var i: usize = 1;
    while (i < slice.len) : (i += 1) {
        const key = slice[i];
        const key_sel = self.selected_flags[i];
        var j: usize = i;
        while (j > 0 and entryLessThan(self.sort_mode, self.sort_asc, key, slice[j - 1])) : (j -= 1) {
            slice[j] = slice[j - 1];
            self.selected_flags[j] = self.selected_flags[j - 1];
        }
        slice[j] = key;
        self.selected_flags[j] = key_sel;
    }
}

fn entryLessThan(mode: files_app.SortMode, asc: bool, a: FileEntry, b: FileEntry) bool {
    if (a.is_dir != b.is_dir) return a.is_dir;
    return switch (mode) {
        .name => blk: {
            const ord = hooks.compareNamesIgnoreCase(a.name(), b.name());
            break :blk if (asc) ord == .lt else ord == .gt;
        },
        .size => if (a.size_bytes != b.size_bytes)
            (if (asc) a.size_bytes < b.size_bytes else a.size_bytes > b.size_bytes)
        else
            hooks.compareNamesIgnoreCase(a.name(), b.name()) == .lt,
        .entry_type => if (@backingInt(a.kind) != @backingInt(b.kind))
            (if (asc) @backingInt(a.kind) < @backingInt(b.kind) else @backingInt(a.kind) > @backingInt(b.kind))
        else
            hooks.compareNamesIgnoreCase(a.name(), b.name()) == .lt,
        .date => blk: {
            const ta: u32 = (@as(u32, a.mod_date) << 16) | a.mod_time;
            const tb: u32 = (@as(u32, b.mod_date) << 16) | b.mod_time;
            break :blk if (ta != tb)
                (if (asc) ta < tb else ta > tb)
            else
                hooks.compareNamesIgnoreCase(a.name(), b.name()) == .lt;
        },
    };
}

pub fn activateVisibleRow(self: *FilesApp, row_idx: usize) void {
    const vis_idx = self.pageStartIndex(self.rows_per_page) + row_idx;
    if (self.isRecursiveSearchActive()) {
        if (vis_idx >= self.search_result_count) return;
        const res = self.search_results[vis_idx];
        var full_buf: [max_path_len]u8 = undefined;
        const full = hooks.joinPath(res.dirPath(), res.entry.name(), &full_buf);
        if (res.entry.is_dir) {
            self.clearSearchState();
            self.handleAction(.{ .navigate_to = full });
            return;
        }
        if (self.open_hook.open_fn) |open_fn| {
            const ok = open_fn(self.open_hook.ctx, hooks.FileKind.fromEntryKind(res.entry.kind), full);
            self.showToast(if (ok) .opened else .cannot_open);
        } else {
            self.showToast(.cannot_open);
        }
        return;
    }
    const raw_idx = self.visibleToRawIndex(vis_idx) orelse return;
    self.selected_entry_idx = raw_idx;
    self.activateSelectedEntryPublic();
}

pub fn openActionSheetForVisibleRow(self: *FilesApp, row_idx: usize) void {
    const vis_idx = self.pageStartIndex(self.rows_per_page) + row_idx;
    if (self.isRecursiveSearchActive()) {
        if (vis_idx >= self.search_result_count) return;
        const res = self.search_results[vis_idx];
        var dir_copy: [max_path_len]u8 = undefined;
        const dp = res.dirPath();
        @memcpy(dir_copy[0..dp.len], dp);
        var nm_copy: [max_name_len]u8 = undefined;
        const nm = res.entry.name();
        @memcpy(nm_copy[0..nm.len], nm);
        self.clearSearchState();
        self.handleAction(.{ .navigate_to = dir_copy[0..dp.len] });
        for (self.entries[0..self.entry_count], 0..) |*e, idx| {
            if (std.mem.eql(u8, e.name(), nm_copy[0..nm.len])) {
                self.selected_entry_idx = idx;
                self.modal = .action_sheet;
                self.dirty_refresh = .fast_du;
                return;
            }
        }
        return;
    }
    const raw_idx = self.visibleToRawIndex(vis_idx) orelse return;
    self.selected_entry_idx = raw_idx;
    self.modal = .action_sheet;
    self.dirty_refresh = .fast_du;
}

pub fn syncFromKeyboard(self: *FilesApp) void {
    const t = self.kb.text();
    const n = @min(t.len, max_name_len);
    @memcpy(self.input_buf[0..n], t[0..n]);
    self.input_len = @intCast(n);
    if (self.modal == .text_input and self.input_purpose == .search) {
        @memcpy(self.search_buf[0..n], t[0..n]);
        self.search_len = @intCast(n);
        self.search_bar_open = true;
        self.page_index = 0;
        rebuildVisibleView(self);
    }
    self.dirty_refresh = .fast_du;
}

pub fn handleAction(self: *FilesApp, action: files_app.Action) void {
    switch (action) {
        .refresh => {
            self.refreshDir(true);
            self.dirty_refresh = .quality_gc16;
        },
        .navigate_to => |target| self.navigateToPathPublic(target),
        .navigate_up => {
            if (self.isAtRoot()) return;
            var parent_buf: [max_path_len]u8 = undefined;
            self.navigateToPathPublic(hooks.parentPath(self.currentPath(), &parent_buf));
        },
        .quick_jump => |qj| self.navigateToPathPublic(qj.path()),
        .cycle_sort => {
            self.sort_mode = self.sort_mode.next();
            self.sort_asc = self.sort_mode.defaultAsc();
            sortEntries(self);
            rebuildVisibleView(self);
            self.page_index = 0;
            self.dirty_refresh = .fast_du;
        },
        .toggle_sort_dir => {
            self.sort_asc = !self.sort_asc;
            sortEntries(self);
            rebuildVisibleView(self);
            self.page_index = 0;
            self.dirty_refresh = .fast_du;
        },
        .set_sort => |mode| {
            self.sort_mode = mode;
            self.sort_asc = mode.defaultAsc();
            sortEntries(self);
            rebuildVisibleView(self);
            self.page_index = 0;
            self.dirty_refresh = .fast_du;
        },
        .set_type_filter => |tf| {
            self.type_filter = tf;
            self.page_index = 0;
            rebuildVisibleView(self);
            self.dirty_refresh = .fast_du;
        },
        .open_search => {
            if (!self.sd_mounted) {
                self.showToast(.sd_not_mounted);
                return;
            }
            self.search_bar_open = true;
            bulk.beginTextInput(self, .search, self.searchQuery());
        },
        .close_search => {
            if (self.modal == .text_input and self.input_purpose == .search) {
                self.modal = .none;
                self.external_keyboard_active = false;
            }
            self.dirty_refresh = .fast_du;
        },
        .toggle_search_recursive => {
            self.search_recursive = !self.search_recursive;
            self.search_bar_open = true;
            self.page_index = 0;
            rebuildVisibleView(self);
            self.dirty_refresh = .fast_du;
        },
        .set_search_query => |q| {
            const n = @min(q.len, max_name_len);
            @memcpy(self.search_buf[0..n], q[0..n]);
            self.search_len = @intCast(n);
            self.search_bar_open = (self.search_len > 0 or self.search_recursive);
            self.page_index = 0;
            rebuildVisibleView(self);
            self.dirty_refresh = .fast_du;
        },
        .clear_search => {
            self.clearSearchState();
            self.page_index = 0;
            rebuildVisibleView(self);
            self.dirty_refresh = .fast_du;
        },
        .activate_row => |row_idx| activateVisibleRow(self, row_idx),
        .open_action_sheet => |row_idx| openActionSheetForVisibleRow(self, row_idx),
        .next_page => {
            if (self.page_index + 1 < self.pageCount()) {
                self.page_index += 1;
                self.dirty_refresh = .fast_du;
                self.settle_gc16_ms = FilesApp.page_settle_delay_ms;
            }
        },
        .prev_page => {
            if (self.page_index > 0) {
                self.page_index -= 1;
                self.dirty_refresh = .fast_du;
                self.settle_gc16_ms = FilesApp.page_settle_delay_ms;
            }
        },
        .jump_pages => |delta| {
            const total = self.pageCount();
            if (total > 0 and delta != 0) {
                const next_idx: usize = if (delta > 0)
                    @min(self.page_index +| @as(usize, @intCast(delta)), total - 1)
                else
                    self.page_index -| @as(usize, @intCast(-@as(i32, delta)));
                if (next_idx != self.page_index) {
                    self.page_index = next_idx;
                    self.dirty_refresh = .fast_du;
                    self.settle_gc16_ms = FilesApp.page_settle_delay_ms;
                }
            }
        },
        .action_sheet_open => {
            if (self.modal != .action_sheet) return;
            self.modal = .none;
            self.activateSelectedEntryPublic();
        },
        .action_sheet_optimize => {
            if (self.modal != .action_sheet) return;
            bulk.startSingleOptimize(self);
        },
        .action_sheet_rename => {
            if (self.modal != .action_sheet) return;
            const entry = self.selectedEntry() orelse {
                self.modal = .none;
                return;
            };
            bulk.beginTextInput(self, .rename_entry, entry.name());
        },
        .action_sheet_move => {
            if (self.modal != .action_sheet) return;
            if (self.selectedEntry() == null) {
                self.modal = .none;
                return;
            }
            self.bulk_move_pending = false;
            bulk.buildMoveTargets(self);
            self.modal = .move_picker;
            self.dirty_refresh = .fast_du;
        },
        .action_sheet_copy => {
            if (self.modal != .action_sheet) return;
            clipboardLoadSelected(self, .copy, false);
        },
        .action_sheet_cut => {
            if (self.modal != .action_sheet) return;
            clipboardLoadSelected(self, .cut, false);
        },
        .action_sheet_delete => {
            if (self.modal != .action_sheet) return;
            if (self.selectedEntry() == null) {
                self.modal = .none;
                return;
            }
            self.bulk_delete_pending = false;
            self.delete_recursive = false;
            self.modal = .delete_confirm;
            self.dirty_refresh = .fast_du;
        },
        .action_sheet_info => {
            if (self.modal != .action_sheet) return;
            if (self.selectedEntry() == null) {
                self.modal = .none;
                return;
            }
            self.modal = .info_sheet;
            self.dirty_refresh = .fast_du;
        },
        .action_sheet_cancel => {
            if (self.modal == .action_sheet) {
                self.modal = .none;
                self.dirty_refresh = .fast_du;
            }
        },
        .info_close => {
            if (self.modal == .info_sheet) {
                self.modal = .none;
                self.dirty_refresh = .fast_du;
            }
        },
        .open_new_folder => {
            if (!self.sd_mounted) {
                self.showToast(.sd_not_mounted);
                return;
            }
            bulk.beginTextInput(self, .new_folder, "");
        },
        .enter_bulk_mode => {
            if (!self.sd_mounted) {
                self.showToast(.sd_not_mounted);
                return;
            }
            self.enterBulkMode();
        },
        .exit_bulk_mode => self.exitBulkMode(),
        .bulk_toggle_row => |row_idx| {
            const vis_idx = self.pageStartIndex(self.rows_per_page) + row_idx;
            if (self.visibleToRawIndex(vis_idx)) |raw_idx| self.toggleSelectIndex(raw_idx);
        },
        .bulk_select_all => self.selectAll(),
        .bulk_clear_selection => self.clearSelection(),
        .bulk_copy => clipboardLoadSelected(self, .copy, true),
        .bulk_cut => clipboardLoadSelected(self, .cut, true),
        .bulk_move => self.startBulkMove(),
        .bulk_delete => self.startBulkDelete(),
        .bulk_optimize => self.startBulkOptimize(),
        .clipboard_paste => clipboardPaste(self),
        .clipboard_clear => {
            self.clipboard.clear();
            self.dirty_refresh = .fast_du;
        },
        .optimize_toggle_keep_original => {
            if (self.modal == .optimize_confirm) {
                self.optimize_keep_original = !self.optimize_keep_original;
                self.dirty_refresh = .fast_du;
            }
        },
        .optimize_confirm => self.confirmOptimize(),
        .optimize_cancel => {
            if (self.modal == .optimize_confirm) {
                self.modal = .none;
                self.optimize_bulk_pending = false;
                self.optimize_keep_original = false;
                self.dirty_refresh = .fast_du;
            }
        },
        .text_input_char => |ch| {
            if (self.modal != .text_input) return;
            if (ch < 0x20 or ch > 0x7E or ch == '/' or ch == '\\') return;
            if (self.input_len < max_name_len) {
                self.input_buf[self.input_len] = ch;
                self.input_len += 1;
                _ = self.kb.pushChar(ch);
                if (self.input_purpose == .search) syncFromKeyboard(self);
                self.dirty_refresh = .fast_du;
            }
        },
        .text_input_backspace => {
            if (self.modal == .text_input and self.input_len > 0) {
                self.input_len -= 1;
                _ = self.kb.backspace();
                if (self.input_purpose == .search) syncFromKeyboard(self);
                self.dirty_refresh = .fast_du;
            }
        },
        .text_input_clear => {
            if (self.modal == .text_input and self.input_len > 0) {
                self.input_len = 0;
                _ = self.kb.clear();
                if (self.input_purpose == .search) syncFromKeyboard(self);
                self.dirty_refresh = .fast_du;
            }
        },
        .text_input_set => |text| {
            if (self.modal != .text_input) return;
            const n = @min(text.len, max_name_len);
            @memcpy(self.input_buf[0..n], text[0..n]);
            self.input_len = @intCast(n);
            self.kb.setText(self.input_buf[0..self.input_len]);
            if (self.input_purpose == .search) syncFromKeyboard(self);
            self.dirty_refresh = .fast_du;
        },
        .text_input_confirm => {
            if (self.modal == .text_input) bulk.confirmTextInput(self);
        },
        .text_input_cancel => {
            if (self.modal == .text_input) {
                self.modal = .none;
                self.external_keyboard_active = false;
                if (self.input_purpose == .search and self.search_len == 0 and !self.search_recursive) {
                    self.search_bar_open = false;
                }
                self.dirty_refresh = .fast_du;
            }
        },
        .move_select_target => |row_idx| {
            if (self.modal != .move_picker) return;
            const abs_idx = self.move_page_index * @max(self.move_rows_per_page, 1) + row_idx;
            if (abs_idx < self.move_target_count) {
                self.move_selected_idx = abs_idx;
                self.dirty_refresh = .fast_du;
            }
        },
        .move_next_page => {
            if (self.modal == .move_picker and self.move_page_index + 1 < self.movePageCount()) {
                self.move_page_index += 1;
                self.dirty_refresh = .fast_du;
            }
        },
        .move_prev_page => {
            if (self.modal == .move_picker and self.move_page_index > 0) {
                self.move_page_index -= 1;
                self.dirty_refresh = .fast_du;
            }
        },
        .move_confirm => {
            if (self.modal == .move_picker) bulk.confirmMove(self);
        },
        .move_cancel => {
            if (self.modal == .move_picker) {
                self.modal = .none;
                self.bulk_move_pending = false;
                self.dirty_refresh = .fast_du;
            }
        },
        .delete_toggle_recursive => {
            if (self.modal == .delete_confirm) {
                self.delete_recursive = !self.delete_recursive;
                self.dirty_refresh = .fast_du;
            }
        },
        .delete_confirm => {
            if (self.modal == .delete_confirm) bulk.confirmDelete(self);
        },
        .delete_cancel => {
            if (self.modal == .delete_confirm) {
                self.modal = .none;
                self.bulk_delete_pending = false;
                self.delete_recursive = false;
                self.dirty_refresh = .fast_du;
            }
        },
        .dismiss_toast => {
            if (self.toast != .none) {
                self.toast = .none;
                self.toast_ttl_ms = 0;
                self.toast_msg_len = 0;
                self.dirty_refresh = .fast_du;
            }
        },
        .go_home => {
            self.modal = .none;
            self.external_keyboard_active = false;
            self.exitBulkMode();
            self.exit_requested = true;
            if (self.launch_home.go_home) |cb| cb(self.launch_home.ctx);
            self.dirty_refresh = .quality_gc16;
        },
    }
}

test "TypeFilter matches entry kinds and buildCopyName preserves extensions cleanly" {
    const dir_e = FileEntry.init("BOOKS", 0, true);
    const book_e = FileEntry.init("Dune.epub", 1024, false);
    const aud_e = FileEntry.init("Track.flac", 2048, false);
    const img_e = FileEntry.init("Photo.jpg", 4096, false);
    const app_e = FileEntry.init("Chess.fwapp", 8192, false);

    try std.testing.expect(TypeFilter.all.matches(&dir_e));
    try std.testing.expect(TypeFilter.dirs.matches(&dir_e));
    try std.testing.expect(!TypeFilter.dirs.matches(&book_e));
    try std.testing.expect(TypeFilter.books.matches(&book_e));
    try std.testing.expect(TypeFilter.audio.matches(&aud_e));
    try std.testing.expect(TypeFilter.images.matches(&img_e));
    try std.testing.expect(TypeFilter.apps.matches(&app_e));
    try std.testing.expect(!TypeFilter.books.matches(&aud_e));

    var nb: [max_name_len]u8 = undefined;
    try std.testing.expectEqualStrings("Dune_copy.epub", buildCopyName("Dune.epub", 1, &nb));
    try std.testing.expectEqualStrings("Dune_copy2.epub", buildCopyName("Dune.epub", 2, &nb));
    try std.testing.expectEqualStrings("README_copy", buildCopyName("README", 1, &nb));
}
