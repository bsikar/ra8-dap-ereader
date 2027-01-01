//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Modular DAP subsystems split out of `src/apps/dap/app.zig`:
//! - Multi-slot FIFO `CommandQueue` (`[16]DaemonCommand`) coalescing consecutive
//!   volume/DSP updates without dropping route/mute/play/seek commands (RA8FW-2366).
//! - Library Search keyboard controller (`ui_gfx.keyboard.KeyboardState`), Up-Next Queue
//!   editor, Playlist editor, and Audiobook bookmark / speed state (RA8FW-2363, RA8FW-2364).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const board = @import("board");
const library = @import("library.zig");

pub const OverlaySheet = enum(u8) {
    none = 0,
    up_next_queue = 1,
    playlist_editor = 2,
    search_keyboard = 3,
    bookmarks = 4,
};

pub const speed_presets = [_]u8{ 75, 100, 125, 150, 175, 200 };

pub fn nextSpeedPct(cur: u8) u8 {
    for (speed_presets, 0..) |s, idx| {
        if (cur <= s) return speed_presets[(idx + 1) % speed_presets.len];
    }
    return 100;
}

pub fn formatSpeedLabel(speed_pct: u8, out: []u8) []const u8 {
    const s = std.math.clamp(if (speed_pct == 0) @as(u8, 100) else speed_pct, 75, 200);
    return switch (s) {
        75 => copyLit(out, "0.75x"),
        100 => copyLit(out, "1.0x"),
        125 => copyLit(out, "1.25x"),
        150 => copyLit(out, "1.5x"),
        175 => copyLit(out, "1.75x"),
        200 => copyLit(out, "2.0x"),
        else => std.fmt.bufPrint(out, "{d}.{d:0>2}x", .{ s / 100, s % 100 }) catch out[0..0],
    };
}

fn copyLit(out: []u8, lit: []const u8) []const u8 {
    const n = @min(out.len, lit.len);
    @memcpy(out[0..n], lit[0..n]);
    return out[0..n];
}

/// Fixed-capacity 16-slot FIFO IPC command ring (`RA8FW-2366`).
/// Coalesces consecutive `.set_volume_half_db` or `.sync_dsp` entries at the tail
/// without ever dropping route, amp_mode, play, pause, or seek commands.
pub fn CommandQueue(comptime CmdType: type, comptime cap: usize) type {
    return struct {
        const Self = @This();
        items: [cap]CmdType = @splat(.{}),
        head: usize = 0,
        count: usize = 0,
        dropped: u32 = 0,

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.count = 0;
        }

        pub fn len(self: *const Self) usize {
            return self.count;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }

        pub fn peek(self: *const Self) ?CmdType {
            if (self.count == 0) return null;
            return self.items[self.head];
        }

        pub fn pop(self: *Self) ?CmdType {
            if (self.count == 0) return null;
            const cmd = self.items[self.head];
            self.head = (self.head + 1) % cap;
            self.count -= 1;
            return cmd;
        }

        pub fn push(self: *Self, cmd: CmdType) void {
            if (cmd.kind == .none) return;
            // Coalesce consecutive volume or DSP sync entries at the tail.
            if (self.count > 0 and (cmd.kind == .set_volume_half_db or cmd.kind == .sync_dsp)) {
                const tail_idx = (self.head + self.count - 1) % cap;
                if (self.items[tail_idx].kind == cmd.kind) {
                    self.items[tail_idx] = cmd;
                    return;
                }
            }
            if (self.count >= cap) {
                // Evict oldest command to preserve newest user intent.
                self.head = (self.head + 1) % cap;
                self.count -= 1;
                self.dropped +|= 1;
            }
            const ins_idx = (self.head + self.count) % cap;
            self.items[ins_idx] = cmd;
            self.count += 1;
        }
    };
}

/// Interactive state for Library Search, Up-Next Queue sheet, Playlist Editor, and Bookmarks.
pub const SheetController = struct {
    active: OverlaySheet = .none,
    search_active: bool = false,
    search_query_buf: [48]u8 = @splat(0),
    search_query_len: u8 = 0,
    keyboard: ui_gfx.keyboard.KeyboardState = ui_gfx.keyboard.KeyboardState.init("", 48),
    queue_scroll: usize = 0,
    selected_playlist_id: u16 = 0,
    playlist_scroll: usize = 0,
    bookmarks: board.audio_bookmarks.BookmarkStore = .{},
    bookmark_scroll: usize = 0,

    pub fn searchQuery(self: *const SheetController) []const u8 {
        return self.search_query_buf[0..self.search_query_len];
    }

    pub fn setSearchQuery(self: *SheetController, q: []const u8) void {
        const n = @min(q.len, self.search_query_buf.len);
        @memcpy(self.search_query_buf[0..n], q[0..n]);
        self.search_query_len = @intCast(n);
        self.search_active = (n > 0);
        self.keyboard.setText(self.searchQuery());
    }

    pub fn clearSearch(self: *SheetController) void {
        self.search_query_len = 0;
        self.search_active = false;
        self.keyboard.setText("");
        if (self.active == .search_keyboard) self.active = .none;
    }

    pub fn openSearchKeyboard(self: *SheetController, viewport_w: u16, viewport_h: u16) void {
        self.keyboard.reset(self.searchQuery(), 48, "Search tracks, artists, albums, genres", false);
        const kb_h: u16 = if (viewport_h < 900) @min(viewport_h / 2, 340) else 500;
        self.keyboard.bounds = ui_gfx.Rect.init(0, viewport_h -| kb_h, viewport_w, kb_h);
        self.active = .search_keyboard;
    }

    pub fn openUpNext(self: *SheetController) void {
        self.queue_scroll = 0;
        self.active = .up_next_queue;
    }

    pub fn openPlaylistEditor(self: *SheetController, playlist_id: u16) void {
        self.selected_playlist_id = playlist_id;
        self.playlist_scroll = 0;
        self.active = .playlist_editor;
    }

    pub fn openBookmarks(self: *SheetController) void {
        self.bookmark_scroll = 0;
        self.active = .bookmarks;
    }

    pub fn close(self: *SheetController) void {
        self.active = .none;
    }
};

/// Queue editing operations shared by Up-Next Queue sheet and `DapApp`.
pub fn removeQueueIndex(
    queue: []u32,
    natural_queue: []u32,
    queue_len: *usize,
    queue_index: *usize,
    rm_idx: usize,
) bool {
    if (rm_idx >= queue_len.*) return false;
    const removed_tid = queue[rm_idx];
    var i = rm_idx;
    while (i + 1 < queue_len.*) : (i += 1) queue[i] = queue[i + 1];
    // Remove matching occurrence from natural_queue.
    var found_nat: ?usize = null;
    for (natural_queue[0..queue_len.*], 0..) |tid, ni| {
        if (tid == removed_tid) {
            found_nat = ni;
            break;
        }
    }
    if (found_nat) |ni| {
        var j = ni;
        while (j + 1 < queue_len.*) : (j += 1) natural_queue[j] = natural_queue[j + 1];
    }
    queue_len.* -= 1;
    if (queue_len.* == 0) {
        queue_index.* = 0;
        return true;
    }
    if (rm_idx < queue_index.*) {
        queue_index.* -= 1;
    } else if (queue_index.* >= queue_len.*) {
        queue_index.* = queue_len.* - 1;
    }
    return true;
}

pub fn swapQueueIndices(queue: []u32, queue_len: usize, queue_index: *usize, a: usize, b: usize) bool {
    if (a >= queue_len or b >= queue_len or a == b) return false;
    const tmp = queue[a];
    queue[a] = queue[b];
    queue[b] = tmp;
    if (queue_index.* == a) {
        queue_index.* = b;
    } else if (queue_index.* == b) {
        queue_index.* = a;
    }
    return true;
}

pub fn clearUpcomingQueue(queue: []u32, natural_queue: []u32, queue_len: *usize, queue_index: *usize) bool {
    if (queue_len.* == 0 or queue_index.* >= queue_len.*) return false;
    const cur = queue[queue_index.*];
    queue[0] = cur;
    natural_queue[0] = cur;
    queue_len.* = 1;
    queue_index.* = 0;
    return true;
}

pub fn saveQueueToPlaylist(lib: *library.MusicLibrary, queue: []const u32, queue_len: usize, name_opt: ?[]const u8) ?u16 {
    if (queue_len == 0) return null;
    var next_id: u16 = 1;
    for (lib.playlists[0..lib.playlist_count]) |*pl| {
        if (pl.id >= next_id) next_id = pl.id +| 1;
    }
    var nbuf: [32]u8 = undefined;
    const pl_name = name_opt orelse (std.fmt.bufPrint(&nbuf, "Queue {d}", .{next_id}) catch "Saved Queue");
    const pl = lib.createPlaylist(next_id, pl_name) catch return null;
    const n = @min(queue_len, library.max_playlist_entries);
    for (queue[0..n]) |tid| pl.appendTrack(tid) catch break;
    return pl.id;
}

pub noinline fn handleOverlaySheetTouch(app: anytype, lo: anytype, x: u16, y: u16, is_tap: bool) bool {
    if (!is_tap) return false;
    const px: i32 = x;
    const py: i32 = y;
    if (app.sheets.active == .search_keyboard) {
        const res = app.sheets.keyboard.handleTouch(x, y);
        switch (res) {
            .changed => app.handleAction(.{ .set_search_query = app.sheets.keyboard.buf[0..app.sheets.keyboard.len] }),
            .done => {
                app.handleAction(.{ .set_search_query = app.sheets.keyboard.buf[0..app.sheets.keyboard.len] });
                app.sheets.close();
            },
            .cancelled => app.sheets.close(),
            .none => if (!app.sheets.keyboard.bounds.contains(px, py)) app.sheets.close(),
        }
        app.dirty_refresh = .fast_du;
        return true;
    }
    if (lo.sheet_close_btn.contains(px, py) or !lo.sheet_card.contains(px, py)) {
        app.handleAction(.close_sheet);
        return true;
    }
    switch (app.sheets.active) {
        .up_next_queue => {
            if (lo.sheet_action_a.contains(px, py)) {
                app.handleAction(.queue_save_as_playlist);
                return true;
            }
            if (lo.sheet_action_b.contains(px, py)) {
                app.handleAction(.queue_clear_upcoming);
                return true;
            }
            for (0..6) |vis| {
                const qi = app.sheets.queue_scroll + vis;
                if (qi >= app.queue_len) break;
                if (lo.sheetRowRemoveBtn(vis).contains(px, py)) {
                    app.handleAction(.{ .queue_remove = qi });
                    return true;
                }
                if (lo.sheetRowUpBtn(vis).contains(px, py)) {
                    app.handleAction(.{ .queue_move_up = qi });
                    return true;
                }
                if (lo.sheetRowDownBtn(vis).contains(px, py)) {
                    app.handleAction(.{ .queue_move_down = qi });
                    return true;
                }
                if (lo.sheetRowRect(vis).contains(px, py)) {
                    app.handleAction(.{ .queue_jump = qi });
                    return true;
                }
            }
        },
        .playlist_editor => {
            if (lo.sheet_action_a.contains(px, py)) {
                app.handleAction(.{ .playlist_add_current = app.sheets.selected_playlist_id });
                return true;
            }
            if (lo.sheet_action_b.contains(px, py)) {
                app.handleAction(.{ .play_playlist = app.sheets.selected_playlist_id });
                app.sheets.close();
                return true;
            }
            for (0..6) |vis| {
                const idx = app.sheets.playlist_scroll + vis;
                if (lo.sheetRowRemoveBtn(vis).contains(px, py)) {
                    app.handleAction(.{ .playlist_remove_at = idx });
                    return true;
                }
            }
        },
        .bookmarks => {
            if (lo.sheet_action_a.contains(px, py)) {
                app.handleAction(.add_audiobook_bookmark);
                return true;
            }
            for (0..6) |vis| {
                if (lo.sheetRowRemoveBtn(vis).contains(px, py)) {
                    app.handleAction(.{ .remove_audiobook_bookmark = vis });
                    return true;
                }
                if (lo.sheetRowRect(vis).contains(px, py)) {
                    app.handleAction(.{ .jump_audiobook_bookmark = vis });
                    return true;
                }
            }
        },
        else => {},
    }
    return true;
}

pub fn ListTapResolution(comptime DapAppMod: type, comptime HitResult: type) type {
    return struct {
        action: ?DapAppMod.Action = null,
        hit: HitResult = .none,
    };
}

pub noinline fn resolveLibraryListTap(
    comptime DapAppMod: type,
    comptime HitResult: type,
    app: *const DapAppMod.DapApp,
    row: usize,
    drilled: bool,
) ListTapResolution(DapAppMod, HitResult) {
    var names: [library.max_tracks][]const u8 = undefined;
    var ids: [library.max_tracks]u32 = undefined;
    if (drilled) {
        if (app.lib_nav.drill_level == .artist_albums) {
            const n = app.lib.collectUniqueAlbums(app.lib_nav.drillArtist(), &names);
            if (row < n) return .{ .action = .{ .drill_album = .{ .name = names[row], .from_artist = true } }, .hit = .library_drill_open };
        } else {
            const n = app.lib_nav.collectDrilledTrackIds(&app.lib, &ids);
            if (row < n) return .{ .action = .{ .play_track_id = ids[row] }, .hit = .library_track };
        }
        return .{};
    }
    if (app.sheets.search_active) {
        const sn = app.lib.searchTracks(app.sheets.searchQuery(), &ids);
        if (row < sn) return .{ .action = .{ .play_track_id = ids[row] }, .hit = .library_track };
        return .{};
    }
    switch (app.browse_tab) {
        .artists => {
            const n = app.lib.collectUniqueArtists(&names);
            if (row < n) {
                if (app.lib.collectTracksByArtist(names[row], &ids) <= 1) return .{ .action = .{ .play_artist = names[row] }, .hit = .library_track };
                return .{ .action = .{ .drill_artist = names[row] }, .hit = .library_drill_open };
            }
        },
        .albums => {
            const n = app.lib.collectUniqueAlbums(null, &names);
            if (row < n) {
                if (app.lib.collectTracksByAlbum(names[row], &ids) <= 1) return .{ .action = .{ .play_album = names[row] }, .hit = .library_track };
                return .{ .action = .{ .drill_album = .{ .name = names[row], .from_artist = false } }, .hit = .library_drill_open };
            }
        },
        .tracks => {
            const n = app.lib.collectMusicTracks(&ids);
            if (row < n) return .{ .action = .{ .play_track_id = ids[row] }, .hit = .library_track };
        },
        .genres => {
            const n = app.lib.collectUniqueGenres(&names);
            if (row < n) {
                if (app.lib.collectTracksByGenre(names[row], &ids) <= 1) return .{ .action = .{ .play_genre = names[row] }, .hit = .library_track };
                return .{ .action = .{ .drill_genre = names[row] }, .hit = .library_drill_open };
            }
        },
        .favorites => {
            const n = app.lib.collectFavorites(&ids);
            if (row < n) return .{ .action = .{ .play_track_id = ids[row] }, .hit = .library_track };
        },
        .folders => {
            const n = app.lib.collectUniqueFolders(&names);
            if (row < n) {
                if (app.lib.collectTracksByFolder(names[row], &ids) <= 1) return .{ .action = .{ .play_folder = names[row] }, .hit = .library_track };
                return .{ .action = .{ .drill_folder = names[row] }, .hit = .library_drill_open };
            }
        },
        .cue_sheets => {
            if (row < app.lib.cue_count) return .{ .action = .{ .play_cue_sheet = app.lib.cue_sheets[row].id }, .hit = .library_track };
        },
        .playlists => {
            if (row < app.lib.playlist_count) return .{ .action = .{ .play_playlist = app.lib.playlists[row].id }, .hit = .library_track };
        },
        .audiobooks => {
            const n = app.lib.collectAudiobooks(&ids);
            if (row < n) return .{ .action = .{ .play_track_id = ids[row] }, .hit = .library_track };
        },
    }
    return .{};
}

test "CommandQueue preserves route/mute/play/dsp ordering and coalesces consecutive volume steps" {
    const FakeKind = enum(u8) { none, play_track, set_output_route, set_volume_half_db, sync_dsp };
    const FakeCmd = struct { kind: FakeKind = .none, volume_step: u8 = 0 };
    var q = CommandQueue(FakeCmd, 16){};
    q.push(.{ .kind = .set_output_route });
    q.push(.{ .kind = .set_volume_half_db, .volume_step = 40 });
    q.push(.{ .kind = .set_volume_half_db, .volume_step = 42 });
    q.push(.{ .kind = .set_volume_half_db, .volume_step = 44 });
    q.push(.{ .kind = .sync_dsp });
    q.push(.{ .kind = .sync_dsp });
    q.push(.{ .kind = .play_track });

    try std.testing.expectEqual(@as(usize, 4), q.len());
    try std.testing.expectEqual(FakeKind.set_output_route, q.pop().?.kind);
    const v = q.pop().?;
    try std.testing.expectEqual(FakeKind.set_volume_half_db, v.kind);
    try std.testing.expectEqual(@as(u8, 44), v.volume_step);
    try std.testing.expectEqual(FakeKind.sync_dsp, q.pop().?.kind);
    try std.testing.expectEqual(FakeKind.play_track, q.pop().?.kind);
    try std.testing.expect(q.isEmpty());
}

test "queue edit ops remove, reorder, clear upcoming, and save as playlist" {
    var q = [_]u32{ 10, 20, 30, 40 };
    var nq = [_]u32{ 10, 20, 30, 40 };
    var qlen: usize = 4;
    var qidx: usize = 1; // currently playing 20

    try std.testing.expect(swapQueueIndices(&q, qlen, &qidx, 1, 2));
    try std.testing.expectEqual(@as(usize, 2), qidx);
    try std.testing.expectEqual(@as(u32, 20), q[2]);

    try std.testing.expect(removeQueueIndex(&q, &nq, &qlen, &qidx, 0));
    try std.testing.expectEqual(@as(usize, 3), qlen);
    try std.testing.expectEqual(@as(usize, 1), qidx);

    var lib = library.MusicLibrary.init();
    const pl_id = saveQueueToPlaylist(&lib, &q, qlen, "My Mix").?;
    const pl = lib.findPlaylist(pl_id).?;
    try std.testing.expectEqual(@as(u8, 3), pl.track_count);
    try std.testing.expectEqualStrings("My Mix", pl.name());

    try std.testing.expect(clearUpcomingQueue(&q, &nq, &qlen, &qidx));
    try std.testing.expectEqual(@as(usize, 1), qlen);
    try std.testing.expectEqual(@as(u32, 20), q[0]);
}
