//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap bulk selection, bulk move/delete, and confirmed `.RBOOK` optimize
//! execution helpers for `src/apps/files/app.zig`.

const std = @import("std");
const hooks = @import("root.zig");
const files_app = @import("app.zig");
const features = @import("features.zig");

const FilesApp = files_app.FilesApp;
const FileError = hooks.FileError;
const OptimizeError = hooks.OptimizeError;
const ToastNotice = files_app.ToastNotice;
const max_name_len = hooks.max_name_len;
const max_path_len = hooks.max_path_len;

pub fn enterBulkMode(self: *FilesApp) void {
    if (!self.bulk_mode) {
        self.bulk_mode = true;
        self.clearSelection();
    }
    self.modal = .none;
    self.external_keyboard_active = false;
    self.bulk_move_pending = false;
    self.bulk_delete_pending = false;
    self.optimize_bulk_pending = false;
    self.dirty_refresh = .fast_du;
}

pub fn exitBulkMode(self: *FilesApp) void {
    self.bulk_mode = false;
    @memset(&self.selected_flags, false);
    self.bulk_move_pending = false;
    self.bulk_delete_pending = false;
    self.optimize_bulk_pending = false;
    self.dirty_refresh = .fast_du;
}

pub fn toggleSelectIndex(self: *FilesApp, idx: usize) void {
    if (idx >= self.entry_count) return;
    self.selected_flags[idx] = !self.selected_flags[idx];
    self.dirty_refresh = .fast_du;
}

pub fn selectAll(self: *FilesApp) void {
    @memset(&self.selected_flags, false);
    for (0..self.entry_count) |i| {
        self.selected_flags[i] = true;
    }
    self.dirty_refresh = .fast_du;
}

pub fn clearSelection(self: *FilesApp) void {
    @memset(&self.selected_flags, false);
    self.dirty_refresh = .fast_du;
}

pub fn selectedCount(self: *const FilesApp) usize {
    var count: usize = 0;
    for (0..self.entry_count) |i| {
        if (self.selected_flags[i]) count += 1;
    }
    return count;
}

pub fn selectedOptimizableCount(self: *const FilesApp) usize {
    var count: usize = 0;
    for (0..self.entry_count) |i| {
        if (!self.selected_flags[i]) continue;
        const e = &self.entries[i];
        if (!e.is_dir and hooks.isOptimizableExt(e.name())) count += 1;
    }
    return count;
}

pub fn startBulkMove(self: *FilesApp) void {
    if (self.selectedCount() == 0) {
        self.showCustomToast(.bulk_empty, "No items selected");
        return;
    }
    self.bulk_move_pending = true;
    self.bulk_delete_pending = false;
    self.optimize_bulk_pending = false;
    buildMoveTargets(self);
    self.modal = .move_picker;
    self.dirty_refresh = .fast_du;
}

pub fn startBulkDelete(self: *FilesApp) void {
    if (self.selectedCount() == 0) {
        self.showCustomToast(.bulk_empty, "No items selected");
        return;
    }
    self.bulk_delete_pending = true;
    self.bulk_move_pending = false;
    self.optimize_bulk_pending = false;
    self.delete_recursive = false;
    self.modal = .delete_confirm;
    self.dirty_refresh = .fast_du;
}

pub fn startBulkOptimize(self: *FilesApp) void {
    if (self.selectedOptimizableCount() == 0) {
        self.showCustomToast(.optimize_none_selected, "No EPUB/CBZ selected");
        return;
    }
    self.optimize_bulk_pending = true;
    self.bulk_move_pending = false;
    self.bulk_delete_pending = false;
    self.optimize_keep_original = false;
    self.modal = .optimize_confirm;
    self.dirty_refresh = .fast_du;
}

pub fn startSingleOptimize(self: *FilesApp) void {
    const entry = self.selectedEntry() orelse {
        self.modal = .none;
        self.showCustomToast(.optimize_none_selected, "No EPUB/CBZ selected");
        return;
    };
    if (entry.is_dir or !hooks.isOptimizableExt(entry.name())) {
        self.modal = .none;
        self.showCustomToast(.optimize_none_selected, "No EPUB/CBZ selected");
        return;
    }
    self.optimize_bulk_pending = false;
    self.bulk_move_pending = false;
    self.bulk_delete_pending = false;
    self.optimize_keep_original = false;
    self.modal = .optimize_confirm;
    self.dirty_refresh = .fast_du;
}

pub fn buildMoveTargets(self: *FilesApp) void {
    self.move_target_count = 0;
    self.move_page_index = 0;
    self.move_selected_idx = 0;

    for (files_app.default_move_roots) |root_p| {
        if (isBlockedMoveDestination(self, root_p)) continue;
        appendMoveTarget(self, root_p);
    }

    for (self.entries[0..self.entry_count]) |*e| {
        if (!e.is_dir) continue;
        var sub_buf: [max_path_len]u8 = undefined;
        const sub_p = hooks.joinPath(self.currentPath(), e.name(), &sub_buf);
        if (isBlockedMoveDestination(self, sub_p)) continue;
        appendMoveTarget(self, sub_p);
    }

    const cur = self.currentPath();
    for (self.move_targets[0..self.move_target_count], 0..) |*mt, idx| {
        if (!std.mem.eql(u8, mt.path(), cur)) {
            self.move_selected_idx = idx;
            break;
        }
    }
}

fn isBlockedMoveDestination(self: *const FilesApp, dst_path: []const u8) bool {
    if (self.bulk_move_pending) {
        for (0..self.entry_count) |i| {
            if (!self.selected_flags[i]) continue;
            const e = &self.entries[i];
            if (!e.is_dir) continue;
            var dir_buf: [max_path_len]u8 = undefined;
            const dir_p = hooks.joinPath(self.currentPath(), e.name(), &dir_buf);
            if (isSameOrChildPath(dst_path, dir_p)) return true;
        }
        return false;
    }
    if (self.selectedEntry()) |e| {
        if (e.is_dir) {
            var dir_buf: [max_path_len]u8 = undefined;
            const dir_p = hooks.joinPath(self.currentPath(), e.name(), &dir_buf);
            return isSameOrChildPath(dst_path, dir_p);
        }
    }
    return false;
}

pub fn confirmMove(self: *FilesApp) void {
    if (self.bulk_move_pending) {
        confirmBulkMove(self);
        return;
    }
    const entry = self.selectedEntry() orelse {
        self.modal = .none;
        return;
    };
    if (self.move_selected_idx >= self.move_target_count) {
        self.modal = .none;
        return;
    }
    const dst_dir = self.move_targets[self.move_selected_idx].path();
    if (std.mem.eql(u8, dst_dir, self.currentPath())) {
        self.modal = .none;
        self.dirty_refresh = .fast_du;
        return;
    }
    const move_fn = self.file_ops.move orelse {
        self.handleOpError(error.SdNotMounted, true);
        return;
    };
    var name_copy: [max_name_len]u8 = undefined;
    const entry_name = name_copy[0..entry.name_len];
    @memcpy(entry_name, entry.name());

    move_fn(self.file_ops.ctx, self.currentPath(), entry_name, dst_dir) catch |err| {
        self.handleOpError(err, true);
        return;
    };
    self.modal = .none;
    self.refreshDir(false);
    self.showToast(.moved);
    self.dirty_refresh = .quality_gc16;
}

pub fn confirmBulkMove(self: *FilesApp) void {
    if (self.move_selected_idx >= self.move_target_count) {
        self.modal = .none;
        self.bulk_move_pending = false;
        return;
    }
    var dst_copy: [max_path_len]u8 = undefined;
    const raw_dst = self.move_targets[self.move_selected_idx].path();
    @memcpy(dst_copy[0..raw_dst.len], raw_dst);
    const dst_dir = dst_copy[0..raw_dst.len];

    if (std.mem.eql(u8, dst_dir, self.currentPath())) {
        self.modal = .none;
        self.bulk_move_pending = false;
        self.dirty_refresh = .fast_du;
        return;
    }
    const move_fn = self.file_ops.move orelse {
        self.bulk_move_pending = false;
        self.handleOpError(error.SdNotMounted, true);
        return;
    };

    var succeeded: usize = 0;
    var skipped: usize = 0;
    var last_err: FileError = error.IoFailed;

    for (0..self.entry_count) |i| {
        if (!self.selected_flags[i]) continue;
        const e = &self.entries[i];
        if (e.is_dir) {
            var dir_buf: [max_path_len]u8 = undefined;
            const dir_p = hooks.joinPath(self.currentPath(), e.name(), &dir_buf);
            if (isSameOrChildPath(dst_dir, dir_p)) {
                skipped += 1;
                last_err = error.InvalidName;
                continue;
            }
        }
        var name_copy: [max_name_len]u8 = undefined;
        const nm = name_copy[0..e.name_len];
        @memcpy(nm, e.name());
        move_fn(self.file_ops.ctx, self.currentPath(), nm, dst_dir) catch |err| {
            if (err == error.SdNotMounted) {
                self.exitBulkMode();
                self.handleOpError(error.SdNotMounted, true);
                return;
            }
            skipped += 1;
            last_err = err;
            continue;
        };
        succeeded += 1;
    }

    self.modal = .none;
    self.exitBulkMode();
    self.refreshDir(false);
    self.dirty_refresh = .quality_gc16;

    var buf: [64]u8 = undefined;
    if (succeeded > 0 and skipped == 0) {
        const msg = if (succeeded == 1)
            "Moved 1 item"
        else
            std.fmt.bufPrint(&buf, "Moved {d} items", .{succeeded}) catch "Moved items";
        self.showCustomToast(.moved, msg);
    } else if (succeeded > 0 and skipped > 0) {
        const msg = std.fmt.bufPrint(&buf, "Moved {d}, {d} skipped", .{ succeeded, skipped }) catch "Moved partially";
        self.showCustomToast(.moved, msg);
    } else if (skipped > 0) {
        self.showToast(ToastNotice.fromFileError(last_err));
    } else {
        self.showCustomToast(.bulk_empty, "No items selected");
    }
}

pub fn confirmDelete(self: *FilesApp) void {
    if (self.bulk_delete_pending) {
        confirmBulkDelete(self);
        return;
    }
    const entry = self.selectedEntry() orelse {
        self.modal = .none;
        return;
    };
    var name_copy: [max_name_len]u8 = undefined;
    const entry_name = name_copy[0..entry.name_len];
    @memcpy(entry_name, entry.name());
    const is_dir = entry.is_dir;

    const recursive = self.delete_recursive;
    self.delete_recursive = false;
    const res: FileError!void = if (is_dir and recursive and self.file_ops.rmdir_recursive != null)
        self.file_ops.rmdir_recursive.?(self.file_ops.ctx, self.currentPath(), entry_name)
    else if (is_dir and self.file_ops.rmdir != null)
        self.file_ops.rmdir.?(self.file_ops.ctx, self.currentPath(), entry_name)
    else if (self.file_ops.delete_entry) |del_fn|
        del_fn(self.file_ops.ctx, self.currentPath(), entry_name, is_dir)
    else
        error.SdNotMounted;

    res catch |err| {
        self.handleOpError(err, true);
        return;
    };
    self.modal = .none;
    self.refreshDir(false);
    self.showToast(.deleted);
    self.dirty_refresh = .quality_gc16;
}

pub fn confirmBulkDelete(self: *FilesApp) void {
    if (self.file_ops.delete_entry == null and self.file_ops.rmdir == null) {
        self.exitBulkMode();
        self.handleOpError(error.SdNotMounted, true);
        return;
    }

    const recursive = self.delete_recursive;
    self.delete_recursive = false;
    var succeeded: usize = 0;
    var skipped: usize = 0;
    var last_err: FileError = error.IoFailed;

    for (0..self.entry_count) |i| {
        if (!self.selected_flags[i]) continue;
        const e = &self.entries[i];
        var name_copy: [max_name_len]u8 = undefined;
        const nm = name_copy[0..e.name_len];
        @memcpy(nm, e.name());
        const is_dir = e.is_dir;

        const res: FileError!void = if (is_dir and recursive and self.file_ops.rmdir_recursive != null)
            self.file_ops.rmdir_recursive.?(self.file_ops.ctx, self.currentPath(), nm)
        else if (is_dir and self.file_ops.rmdir != null)
            self.file_ops.rmdir.?(self.file_ops.ctx, self.currentPath(), nm)
        else if (self.file_ops.delete_entry) |del_fn|
            del_fn(self.file_ops.ctx, self.currentPath(), nm, is_dir)
        else
            error.SdNotMounted;

        res catch |err| {
            if (err == error.SdNotMounted) {
                self.exitBulkMode();
                self.handleOpError(error.SdNotMounted, true);
                return;
            }
            skipped += 1;
            last_err = err;
            continue;
        };
        succeeded += 1;
    }

    self.modal = .none;
    self.exitBulkMode();
    self.refreshDir(false);
    self.dirty_refresh = .quality_gc16;

    var buf: [64]u8 = undefined;
    if (succeeded > 0 and skipped == 0) {
        const msg = if (succeeded == 1)
            "Deleted 1 item"
        else
            std.fmt.bufPrint(&buf, "Deleted {d} items", .{succeeded}) catch "Deleted items";
        self.showCustomToast(.deleted, msg);
    } else if (succeeded > 0 and skipped > 0) {
        const msg = std.fmt.bufPrint(&buf, "Deleted {d}, {d} skipped", .{ succeeded, skipped }) catch "Deleted partially";
        self.showCustomToast(.deleted, msg);
    } else if (skipped > 0) {
        self.showToast(ToastNotice.fromFileError(last_err));
    } else {
        self.showCustomToast(.bulk_empty, "No items selected");
    }
}

fn runOptimizeSingle(
    self: *FilesApp,
    hook: hooks.OptimizeFileHook,
    abs_path: []const u8,
    entry_name: []const u8,
    keep_orig: bool,
) OptimizeError!hooks.OptimizeReport {
    if (!keep_orig) return hook.optimize_fn(hook.ctx, abs_path);
    if (hook.optimize_keep_fn) |keep_fn| return keep_fn(hook.ctx, abs_path);
    const copy_fn = self.file_ops.copy_entry orelse return error.BackendUnavailable;
    const rename_fn = self.file_ops.rename orelse return error.BackendUnavailable;

    var bk_buf: [max_name_len]u8 = undefined;
    const bk_prefix = "~BK_";
    const take = @min(entry_name.len, max_name_len - bk_prefix.len);
    @memcpy(bk_buf[0..bk_prefix.len], bk_prefix);
    @memcpy(bk_buf[bk_prefix.len..][0..take], entry_name[0..take]);
    const bk_name = bk_buf[0 .. bk_prefix.len + take];

    copy_fn(self.file_ops.ctx, self.currentPath(), entry_name, self.currentPath(), bk_name) catch |err| {
        return switch (err) {
            error.DiskFull => error.LowSpace,
            error.SdNotMounted => error.SdNotMounted,
            else => error.IoError,
        };
    };
    const report = hook.optimize_fn(hook.ctx, abs_path) catch |err| {
        if (self.file_ops.delete_entry) |del_fn| del_fn(self.file_ops.ctx, self.currentPath(), bk_name, false) catch {};
        return err;
    };
    rename_fn(self.file_ops.ctx, self.currentPath(), bk_name, entry_name) catch |err| {
        if (err == error.NameExists) {
            if (self.file_ops.delete_entry) |del_fn| del_fn(self.file_ops.ctx, self.currentPath(), bk_name, false) catch {};
        }
    };
    return report;
}

pub fn confirmOptimize(self: *FilesApp) void {
    // Safety invariant: never execute destructive optimize unless optimize_confirm modal is open.
    if (self.modal != .optimize_confirm) return;
    self.modal = .none;

    const is_bulk = self.optimize_bulk_pending;
    const keep_orig = self.optimize_keep_original;
    self.optimize_bulk_pending = false;
    self.optimize_keep_original = false;

    const hook = self.optimize_hook orelse {
        if (is_bulk) self.exitBulkMode();
        self.showCustomToast(.optimize_unavailable, "Optimize unavailable");
        return;
    };

    if (!is_bulk) {
        const entry = self.selectedEntry() orelse {
            self.showCustomToast(.optimize_none_selected, "No EPUB/CBZ selected");
            return;
        };
        if (entry.is_dir or !hooks.isOptimizableExt(entry.name())) {
            self.showCustomToast(.optimize_none_selected, "No EPUB/CBZ selected");
            return;
        }
        var name_copy: [max_name_len]u8 = undefined;
        const nm = name_copy[0..entry.name_len];
        @memcpy(nm, entry.name());
        var path_buf: [max_path_len]u8 = undefined;
        const abs_path = hooks.joinPath(self.currentPath(), nm, &path_buf);
        const report = runOptimizeSingle(self, hook, abs_path, nm, keep_orig) catch |err| {
            emitOptimizeErrorToast(self, err);
            return;
        };
        self.refreshDir(false);
        self.dirty_refresh = .quality_gc16;
        if (keep_orig) {
            self.showCustomToast(.optimize_ok, "Saved .RBOOK (original kept)");
        } else {
            emitOptimizeSavedToast(self, report.saved_bytes, report.original_bytes);
        }
        return;
    }

    var opt_ok: usize = 0;
    var opt_err: usize = 0;
    var first_err: OptimizeError = error.IoError;
    var total_saved: u64 = 0;
    var total_orig: u64 = 0;

    for (0..self.entry_count) |i| {
        if (!self.selected_flags[i]) continue;
        const e = &self.entries[i];
        if (e.is_dir or !hooks.isOptimizableExt(e.name())) continue;
        var name_copy: [max_name_len]u8 = undefined;
        const nm = name_copy[0..e.name_len];
        @memcpy(nm, e.name());
        var path_buf: [max_path_len]u8 = undefined;
        const abs_path = hooks.joinPath(self.currentPath(), nm, &path_buf);
        const report = runOptimizeSingle(self, hook, abs_path, nm, keep_orig) catch |err| {
            if (err == error.SdNotMounted) {
                self.exitBulkMode();
                self.sd_mounted = false;
                self.entry_count = 0;
                self.showToast(.sd_not_mounted);
                return;
            }
            if (opt_err == 0) first_err = err;
            opt_err += 1;
            if (err == error.LowSpace or err == error.BackendUnavailable) break;
            continue;
        };
        opt_ok += 1;
        total_saved +|= report.saved_bytes;
        total_orig +|= report.original_bytes;
    }

    self.exitBulkMode();
    self.refreshDir(false);
    self.dirty_refresh = .quality_gc16;

    if (opt_ok == 0 and opt_err == 0) {
        self.showCustomToast(.optimize_none_selected, "No EPUB/CBZ selected");
    } else if (opt_ok > 0 and opt_err == 0) {
        if (keep_orig) {
            self.showCustomToast(.optimize_ok, "Saved .RBOOK (originals kept)");
        } else {
            emitOptimizeSavedToast(self, total_saved, total_orig);
        }
    } else if (opt_ok == 0) {
        emitOptimizeErrorToast(self, first_err);
    } else {
        var buf: [64]u8 = undefined;
        const msg = switch (first_err) {
            error.LowSpace => "Low space: original kept",
            error.VerificationFailed => "Verify failed: original kept",
            else => std.fmt.bufPrint(&buf, "Optimized {d}, {d} kept", .{ opt_ok, opt_err }) catch "Optimized partially",
        };
        self.showCustomToast(.optimize_ok, msg);
    }
}

fn emitOptimizeSavedToast(self: *FilesApp, saved_bytes: u64, original_bytes: u64) void {
    const pct: u64 = if (original_bytes > 0)
        @min(@as(u64, 100), (saved_bytes *| 100) / original_bytes)
    else
        0;
    var buf: [48]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Optimized: saved {d}%", .{pct}) catch "Optimized: saved 0%";
    self.showCustomToast(.optimize_ok, msg);
}

fn emitOptimizeErrorToast(self: *FilesApp, err: OptimizeError) void {
    switch (err) {
        error.LowSpace => self.showCustomToast(.optimize_low_space, "Low space: original kept"),
        error.VerificationFailed => self.showCustomToast(.optimize_verify_failed, "Verify failed: original kept"),
        error.BackendUnavailable => self.showCustomToast(.optimize_unavailable, "Optimize unavailable"),
        error.NotSupported => self.showCustomToast(.optimize_none_selected, "No EPUB/CBZ selected"),
        error.SdNotMounted => {
            self.sd_mounted = false;
            self.entry_count = 0;
            self.showToast(.sd_not_mounted);
        },
        error.IoError => self.showCustomToast(.io_failed, "Optimize failed: original kept"),
    }
}

pub fn isSameOrChildPath(path: []const u8, ancestor: []const u8) bool {
    if (std.mem.eql(u8, path, ancestor)) return true;
    if (std.mem.eql(u8, ancestor, "/")) return true;
    return path.len > ancestor.len and std.mem.startsWith(u8, path, ancestor) and path[ancestor.len] == '/';
}

pub fn appendMoveTarget(self: *FilesApp, raw_path: []const u8) void {
    if (self.move_target_count >= hooks.max_move_targets) return;
    var norm_buf: [max_path_len]u8 = undefined;
    const norm = hooks.normalizePath(raw_path, &norm_buf);
    for (self.move_targets[0..self.move_target_count]) |*existing| {
        if (std.mem.eql(u8, existing.path(), norm)) return;
    }
    var mt: files_app.MoveTarget = .{};
    @memcpy(mt.path_buf[0..norm.len], norm);
    mt.path_len = @intCast(norm.len);
    self.move_targets[self.move_target_count] = mt;
    self.move_target_count += 1;
}

pub fn beginTextInput(self: *FilesApp, purpose: hooks.TextInputPurpose, initial: []const u8) void {
    self.input_purpose = purpose;
    const n = @min(initial.len, max_name_len);
    @memcpy(self.input_buf[0..n], initial[0..n]);
    self.input_len = @intCast(n);
    const placeholder: []const u8 = switch (purpose) {
        .new_folder => "Folder name...",
        .rename_entry => "New name...",
        .search => "Search files...",
    };
    self.kb.reset(self.input_buf[0..self.input_len], max_name_len, placeholder, false);
    self.modal = .text_input;
    self.external_keyboard_active = false;
    if (self.text_input_hook.requestTextInput) |req_fn| {
        self.external_keyboard_active = req_fn(
            self.text_input_hook.ctx,
            purpose,
            self.input_buf[0..self.input_len],
            max_name_len,
        );
    }
    self.dirty_refresh = .fast_du;
}

pub fn confirmTextInput(self: *FilesApp) void {
    if (self.input_purpose == .search) {
        const q = std.mem.trim(u8, self.inputText(), " \t");
        const n = @min(q.len, max_name_len);
        @memcpy(self.search_buf[0..n], q[0..n]);
        self.search_len = @intCast(n);
        self.search_bar_open = (self.search_len > 0 or self.search_recursive);
        self.modal = .none;
        self.external_keyboard_active = false;
        self.page_index = 0;
        features.rebuildVisibleView(self);
        self.dirty_refresh = .fast_du;
        return;
    }

    const candidate = std.mem.trim(u8, self.inputText(), " \t");
    if (!hooks.isValidEntryName(candidate)) {
        self.showToast(.invalid_name);
        return;
    }

    switch (self.input_purpose) {
        .search => unreachable,
        .new_folder => {
            const mkdir_fn = self.file_ops.mkdir orelse {
                self.handleOpError(error.SdNotMounted, true);
                return;
            };
            mkdir_fn(self.file_ops.ctx, self.currentPath(), candidate) catch |err| {
                self.handleOpError(err, false);
                return;
            };
            self.modal = .none;
            self.external_keyboard_active = false;
            self.refreshDir(false);
            self.showToast(.created);
            self.dirty_refresh = .quality_gc16;
        },
        .rename_entry => {
            const entry = self.selectedEntry() orelse {
                self.modal = .none;
                self.external_keyboard_active = false;
                return;
            };
            var old_buf: [max_name_len]u8 = undefined;
            const old_name = old_buf[0..entry.name_len];
            @memcpy(old_name, entry.name());
            if (std.mem.eql(u8, old_name, candidate)) {
                self.modal = .none;
                self.external_keyboard_active = false;
                self.dirty_refresh = .fast_du;
                return;
            }
            const rename_fn = self.file_ops.rename orelse {
                self.handleOpError(error.SdNotMounted, true);
                return;
            };
            rename_fn(self.file_ops.ctx, self.currentPath(), old_name, candidate) catch |err| {
                self.handleOpError(err, false);
                return;
            };
            self.modal = .none;
            self.external_keyboard_active = false;
            self.refreshDir(false);
            self.showToast(.renamed);
            self.dirty_refresh = .quality_gc16;
        },
    }
}

test "bulk selection, empty guards, and isSameOrChildPath invariants" {
    var app = FilesApp.init();
    app.entries[0] = hooks.FileEntry.init("BOOKS", 0, true);
    app.entries[1] = hooks.FileEntry.init("Dune.EPUB", 1024, false);
    app.entries[2] = hooks.FileEntry.init("Manga.cbz", 2048, false);
    app.entries[3] = hooks.FileEntry.init("Track.FLAC", 4096, false);
    app.entry_count = 4;

    // Empty guards keep modal closed and surface toast notices.
    enterBulkMode(&app);
    try std.testing.expect(app.bulk_mode);
    try std.testing.expectEqual(@as(usize, 0), selectedCount(&app));
    startBulkMove(&app);
    try std.testing.expectEqual(files_app.ModalState.none, app.modal);
    try std.testing.expectEqual(ToastNotice.bulk_empty, app.toast);
    startBulkDelete(&app);
    try std.testing.expectEqual(files_app.ModalState.none, app.modal);
    startBulkOptimize(&app);
    try std.testing.expectEqual(files_app.ModalState.none, app.modal);
    try std.testing.expectEqual(ToastNotice.optimize_none_selected, app.toast);

    // Selection toggles, OOB ignored, and optimizable count excludes dirs and FLAC.
    toggleSelectIndex(&app, 99);
    toggleSelectIndex(&app, 1);
    toggleSelectIndex(&app, 3);
    try std.testing.expectEqual(@as(usize, 2), selectedCount(&app));
    try std.testing.expectEqual(@as(usize, 1), selectedOptimizableCount(&app));
    selectAll(&app);
    try std.testing.expectEqual(@as(usize, 4), selectedCount(&app));
    try std.testing.expectEqual(@as(usize, 2), selectedOptimizableCount(&app));
    clearSelection(&app);
    try std.testing.expectEqual(@as(usize, 0), selectedCount(&app));

    // isSameOrChildPath catches root, exact match, child, and avoids prefix collisions.
    try std.testing.expect(isSameOrChildPath("/BOOKS", "/"));
    try std.testing.expect(isSameOrChildPath("/BOOKS", "/BOOKS"));
    try std.testing.expect(isSameOrChildPath("/BOOKS/SCI", "/BOOKS"));
    try std.testing.expect(!isSameOrChildPath("/BOOKSTORE", "/BOOKS"));
    try std.testing.expect(!isSameOrChildPath("/MUSIC", "/BOOKS"));

    exitBulkMode(&app);
    try std.testing.expect(!app.bulk_mode);
    try std.testing.expect(!app.bulk_move_pending);
    try std.testing.expect(!app.bulk_delete_pending);
    try std.testing.expect(!app.optimize_bulk_pending);
}

test "bulk move target blocking, partial move/delete, and optimize confirmation guard" {
    const MockOps = struct {
        moves: usize = 0,
        deletes: usize = 0,
        rmdirs: usize = 0,
        opt_calls: usize = 0,
        fail_move_name: []const u8 = "",
        unmount_on_delete: bool = false,
        opt_err: ?OptimizeError = null,

        fn listDir(_: ?*anyopaque, _: []const u8, out: []hooks.FileEntry) FileError!usize {
            out[0] = hooks.FileEntry.init("BOOKS", 0, true);
            out[1] = hooks.FileEntry.init("A.EPUB", 1000, false);
            out[2] = hooks.FileEntry.init("B.CBZ", 2000, false);
            return 3;
        }
        fn move(raw: ?*anyopaque, _: []const u8, name: []const u8, _: []const u8) FileError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, name, self.fail_move_name)) return error.NameExists;
            self.moves += 1;
        }
        fn del(raw: ?*anyopaque, _: []const u8, _: []const u8, is_dir: bool) FileError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.unmount_on_delete) return error.SdNotMounted;
            if (is_dir) return error.InvalidName;
            self.deletes += 1;
        }
        fn rmdir(raw: ?*anyopaque, _: []const u8, _: []const u8) FileError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.rmdirs += 1;
        }
        fn optimize(raw: ?*anyopaque, _: []const u8) OptimizeError!hooks.OptimizeReport {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.opt_calls += 1;
            if (self.opt_err) |e| return e;
            return .{ .original_bytes = 1000, .optimized_bytes = 600, .saved_bytes = 400, .pages = 10 };
        }
    };

    var ops = MockOps{};
    var app = FilesApp.init();
    app.attachFileOps(.{
        .ctx = &ops,
        .list_dir = MockOps.listDir,
        .move = MockOps.move,
        .delete_entry = MockOps.del,
        .rmdir = MockOps.rmdir,
    });
    app.setOptimizeHook(.{ .ctx = &ops, .optimize_fn = MockOps.optimize });
    app.onEnter();

    // Blocking self/child when selected directory BOOKS is in bulk move.
    enterBulkMode(&app);
    toggleSelectIndex(&app, 0); // BOOKS dir
    toggleSelectIndex(&app, 1); // A.EPUB
    startBulkMove(&app);
    try std.testing.expectEqual(files_app.ModalState.move_picker, app.modal);
    for (app.move_targets[0..app.move_target_count]) |*mt| {
        try std.testing.expect(!std.mem.eql(u8, mt.path(), "/BOOKS"));
        try std.testing.expect(!std.mem.startsWith(u8, mt.path(), "/BOOKS/"));
    }
    try std.testing.expect(!std.mem.eql(u8, app.move_targets[app.move_selected_idx].path(), "/"));

    // Move picks /MUSIC (non-currentPath) and skips conflicting file cleanly.
    ops.fail_move_name = "A.EPUB";
    confirmBulkMove(&app);
    try std.testing.expectEqual(@as(usize, 1), ops.moves);
    try std.testing.expect(!app.bulk_mode);
    try std.testing.expectEqualStrings("Moved 1, 1 skipped", app.toastText());

    // Mixed bulk delete routes dir -> rmdir and file -> delete_entry.
    enterBulkMode(&app);
    toggleSelectIndex(&app, 0);
    toggleSelectIndex(&app, 1);
    startBulkDelete(&app);
    try std.testing.expectEqual(files_app.ModalState.delete_confirm, app.modal);
    confirmBulkDelete(&app);
    try std.testing.expectEqual(@as(usize, 1), ops.rmdirs);
    try std.testing.expectEqual(@as(usize, 1), ops.deletes);
    try std.testing.expectEqualStrings("Deleted 2 items", app.toastText());

    // Safety invariant: confirmOptimize is a strict no-op unless optimize_confirm modal is open.
    confirmOptimize(&app);
    try std.testing.expectEqual(@as(usize, 0), ops.opt_calls);

    // Bulk optimize succeeds and reports saved percentage.
    enterBulkMode(&app);
    toggleSelectIndex(&app, 1);
    toggleSelectIndex(&app, 2);
    startBulkOptimize(&app);
    try std.testing.expectEqual(files_app.ModalState.optimize_confirm, app.modal);
    confirmOptimize(&app);
    try std.testing.expectEqual(@as(usize, 2), ops.opt_calls);
    try std.testing.expectEqualStrings("Optimized: saved 40%", app.toastText());

    // LowSpace error aborts remaining bulk optimize items immediately and keeps original.
    ops.opt_calls = 0;
    ops.opt_err = error.LowSpace;
    enterBulkMode(&app);
    toggleSelectIndex(&app, 1);
    toggleSelectIndex(&app, 2);
    startBulkOptimize(&app);
    confirmOptimize(&app);
    try std.testing.expectEqual(@as(usize, 1), ops.opt_calls);
    try std.testing.expectEqual(ToastNotice.optimize_low_space, app.toast);

    // SdNotMounted during bulk delete exits bulk mode and marks SD unmounted.
    ops.unmount_on_delete = true;
    enterBulkMode(&app);
    toggleSelectIndex(&app, 1);
    startBulkDelete(&app);
    confirmBulkDelete(&app);
    try std.testing.expect(!app.bulk_mode);
    try std.testing.expectEqual(ToastNotice.sd_not_mounted, app.toast);
}
