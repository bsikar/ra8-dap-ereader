//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Saved-position store with deterministic LRU (`min timestamp_s`) eviction
//! and KOSync progress reconciliation helpers extracted from `controller.zig`.

const std = @import("std");
const library_mod = @import("library.zig");
const reader_mod = @import("reader.zig");
const sync_mod = @import("sync.zig");

pub const SavedPosition = reader_mod.SavedPosition;
pub const ProgressSnapshot = sync_mod.ProgressSnapshot;
pub const SyncAction = sync_mod.SyncAction;
pub const UserConflictChoice = sync_mod.UserConflictChoice;
pub const max_saved_positions: usize = library_mod.max_books;

pub fn findSavedPosition(positions: []const SavedPosition, count: usize, book_id: u32) ?SavedPosition {
    for (positions[0..count]) |pos| {
        if (pos.book_id == book_id) return pos;
    }
    return null;
}

/// Inserts or updates `pos` in `positions[0..count.*]`. When full, evicts the
/// least-recently-used slot (minimum `timestamp_s`, breaking ties by lowest index)
/// instead of silently dropping the new book's reading position.
pub fn upsertSavedPosition(positions: *[max_saved_positions]SavedPosition, count: *usize, pos: SavedPosition) void {
    for (positions[0..count.*]) |*slot| {
        if (slot.book_id == pos.book_id) {
            slot.* = pos;
            return;
        }
    }
    if (count.* < max_saved_positions) {
        positions[count.*] = pos;
        count.* += 1;
        return;
    }
    if (max_saved_positions == 0) return;

    var victim_idx: usize = 0;
    var oldest_ts: u64 = positions[0].timestamp_s;
    for (1..count.*) |i| {
        if (positions[i].timestamp_s < oldest_ts) {
            oldest_ts = positions[i].timestamp_s;
            victim_idx = i;
        }
    }
    positions[victim_idx] = pos;
}

pub fn removeSavedPosition(positions: *[max_saved_positions]SavedPosition, count: *usize, book_id: u32) void {
    for (0..count.*) |i| {
        if (positions[i].book_id != book_id) continue;
        std.mem.copyForwards(
            SavedPosition,
            positions[i .. count.* - 1],
            positions[i + 1 .. count.*],
        );
        count.* -= 1;
        return;
    }
}

pub fn resolveBookDocHash(ctrl: anytype, book_id: u32, out: *[sync_mod.max_doc_hash_len]u8) ?[]const u8 {
    const book = ctrl.shelf.findBook(book_id) orelse return null;
    return library_mod.computeDocHashHex(book, out);
}

pub fn persistPosition(ctrl: anytype, pos: SavedPosition) void {
    const total_pages: u32 = if (ctrl.engine.book_open and ctrl.engine.book_id == pos.book_id)
        @max(ctrl.engine.total_pages, 1)
    else if (ctrl.shelf.findBook(pos.book_id)) |b|
        @max(b.total_pages, 1)
    else
        @max(pos.page_index +| 1, 1);
    _ = ctrl.shelf.updateProgress(pos.book_id, pos.page_index, total_pages, pos.timestamp_s) catch {};
    upsertSavedPosition(&ctrl.saved_positions, &ctrl.saved_position_count, pos);

    var doc_hash_buf: [sync_mod.max_doc_hash_len]u8 = undefined;
    if (resolveBookDocHash(ctrl, pos.book_id, &doc_hash_buf)) |doc_hash| {
        const snap = ProgressSnapshot.make(
            pos.book_id,
            doc_hash,
            pos.page_index,
            pos.progress_permille,
            pos.timestamp_s,
            "ereader",
        );
        ctrl.sync.kosync.enqueueLocalProgress(snap) catch {};
    }
}

pub fn applyRemoteKosync(ctrl: anytype, remote: ProgressSnapshot) SyncAction {
    const local_pos = findSavedPosition(&ctrl.saved_positions, ctrl.saved_position_count, remote.book_id) orelse SavedPosition{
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
    const res = ctrl.sync.kosync.reconcile(local, remote);
    switch (res.action) {
        .pull_remote => applyWinningSnapshot(ctrl, res.winner),
        .conflict_pending => {
            ctrl.screen = .kosync_conflict;
            ctrl.markDirty(.gc16_full);
        },
        .in_sync, .push_local => {},
    }
    return res.action;
}

pub fn resolveKosyncConflict(ctrl: anytype, choice: UserConflictChoice) @import("controller.zig").ControllerError!SyncAction {
    const res = ctrl.sync.kosync.resolvePendingConflict(choice) catch return error.NoPendingConflict;
    if (res.action == .pull_remote) {
        applyWinningSnapshot(ctrl, res.winner);
    }
    ctrl.screen = if (ctrl.engine.book_open) .reading else .library;
    ctrl.markDirty(.gc16_full);
    return res.action;
}

pub fn applyWinningSnapshot(ctrl: anytype, win: ProgressSnapshot) void {
    const total = if (ctrl.shelf.findBook(win.book_id)) |b| b.total_pages else ctrl.engine.total_pages;
    _ = ctrl.shelf.updateProgress(win.book_id, win.page_index, total, win.timestamp_s) catch {};
    if (ctrl.engine.book_open and ctrl.engine.book_id == win.book_id) {
        _ = ctrl.engine.jumpToPage(
            @min(win.page_index, ctrl.engine.total_pages -| 1),
            false,
            ctrl.settings,
        ) catch {};
    }
    const pos = SavedPosition{
        .book_id = win.book_id,
        .page_index = win.page_index,
        .progress_permille = win.progress_permille,
        .timestamp_s = win.timestamp_s,
    };
    upsertSavedPosition(&ctrl.saved_positions, &ctrl.saved_position_count, pos);
    ctrl.markDirty(.gc16_full);
}

test "position_sync evicts oldest timestamp_s slot (LRU) when saved_positions reaches capacity" {
    const ctrl_mod = @import("controller.zig");
    var ctrl = ctrl_mod.ReaderController.init();

    // Fill all max_saved_positions slots with timestamps 1000..1000+N-1.
    for (0..max_saved_positions) |i| {
        const id: u32 = @intCast(i + 1);
        ctrl.recordSavedPosition(.{
            .book_id = id,
            .page_index = @intCast(i),
            .progress_permille = 100,
            .timestamp_s = 1000 + @as(u64, i),
        });
    }
    try std.testing.expectEqual(max_saved_positions, ctrl.saved_position_count);

    // Refresh book 1 (formerly oldest) to a newer timestamp so book 2 becomes the LRU victim.
    ctrl.recordSavedPosition(.{
        .book_id = 1,
        .page_index = 42,
        .progress_permille = 500,
        .timestamp_s = 5000,
    });
    try std.testing.expectEqual(max_saved_positions, ctrl.saved_position_count);

    // Inserting a brand-new book must evict book 2 (timestamp 1001), NOT drop the new book.
    const new_id: u32 = @intCast(max_saved_positions + 100);
    ctrl.recordSavedPosition(.{
        .book_id = new_id,
        .page_index = 7,
        .progress_permille = 250,
        .timestamp_s = 6000,
    });
    try std.testing.expectEqual(max_saved_positions, ctrl.saved_position_count);
    try std.testing.expectEqual(@as(?SavedPosition, null), ctrl.findSavedPosition(2));
    try std.testing.expectEqual(@as(u32, 42), ctrl.findSavedPosition(1).?.page_index);
    try std.testing.expectEqual(@as(u32, 7), ctrl.findSavedPosition(new_id).?.page_index);

    // Remote KOSync pull at capacity also evicts the next LRU slot (book 3, ts 1002).
    const remote_id: u32 = @intCast(max_saved_positions + 200);
    const snap = ProgressSnapshot.make(remote_id, "abc123", 19, 300, 7000, "phone");
    const act = ctrl.applyRemoteKosync(snap);
    try std.testing.expectEqual(SyncAction.pull_remote, act);
    try std.testing.expectEqual(@as(?SavedPosition, null), ctrl.findSavedPosition(3));
    try std.testing.expectEqual(@as(u32, 19), ctrl.findSavedPosition(remote_id).?.page_index);
}
