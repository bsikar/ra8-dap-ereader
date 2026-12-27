//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap bulk selection, bulk move/delete, and confirmed `.RBOOK` optimize
//! execution helpers for `src/apps/files/app.zig`.

const std = @import("std");
const hooks = @import("root.zig");
const files_app = @import("app.zig");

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

    const res: FileError!void = if (is_dir and self.file_ops.rmdir != null)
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

        const res: FileError!void = if (is_dir and self.file_ops.rmdir != null)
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

pub fn confirmOptimize(self: *FilesApp) void {
    // Safety invariant: never execute destructive optimize unless optimize_confirm modal is open.
    if (self.modal != .optimize_confirm) return;
    self.modal = .none;

    const is_bulk = self.optimize_bulk_pending;
    self.optimize_bulk_pending = false;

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
        var path_buf: [max_path_len]u8 = undefined;
        const abs_path = hooks.joinPath(self.currentPath(), entry.name(), &path_buf);
        const report = hook.optimize_fn(hook.ctx, abs_path) catch |err| {
            emitOptimizeErrorToast(self, err);
            return;
        };
        self.refreshDir(false);
        self.dirty_refresh = .quality_gc16;
        emitOptimizeSavedToast(self, report.saved_bytes, report.original_bytes);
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
        var path_buf: [max_path_len]u8 = undefined;
        const abs_path = hooks.joinPath(self.currentPath(), e.name(), &path_buf);
        const report = hook.optimize_fn(hook.ctx, abs_path) catch |err| {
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
        emitOptimizeSavedToast(self, total_saved, total_orig);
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
    const candidate = std.mem.trim(u8, self.inputText(), " \t");
    if (!hooks.isValidEntryName(candidate)) {
        self.showToast(.invalid_name);
        return;
    }

    switch (self.input_purpose) {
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
