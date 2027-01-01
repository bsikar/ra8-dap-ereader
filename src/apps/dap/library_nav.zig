//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! DAP Library pagination, per-tab scroll offsets, A-Z fast-jump rail,
//! Artist/Album/Folder drill-down breadcrumb stack (`LibraryViewStack`),
//! and whole-group action-sheet resolution.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const library = @import("library.zig");

pub const az_letters: []const u8 = "#ABCDEFGHIJKLMNOPQRSTUVWXYZ";

pub const DrillLevel = enum(u8) {
    root,
    artist_albums,
    album_tracks,
    folder_tracks,
    genre_tracks,
};

pub const GroupTargetKind = enum(u8) {
    single_track,
    artist,
    album,
    folder,
    genre,
    cue_sheet,
    playlist,
};

pub const LibraryViewStack = struct {
    per_tab_offset: [library.browse_tab_count]usize = @splat(0),
    drill_level: DrillLevel = .root,
    drill_from_artist: bool = false,
    drill_artist_buf: [library.max_name_len]u8 = @splat(0),
    drill_artist_len: u8 = 0,
    drill_album_buf: [library.max_name_len]u8 = @splat(0),
    drill_album_len: u8 = 0,
    drill_folder_buf: [library.max_path_len]u8 = @splat(0),
    drill_folder_len: u8 = 0,
    drill_genre_buf: [24]u8 = @splat(0),
    drill_genre_len: u8 = 0,
    drill_offset: usize = 0,
    artist_albums_offset: usize = 0,

    modal_group_kind: GroupTargetKind = .single_track,
    modal_group_name_buf: [library.max_path_len]u8 = @splat(0),
    modal_group_name_len: u8 = 0,
    modal_group_id: u16 = 0,

    pub fn isDrilled(self: *const LibraryViewStack) bool {
        return self.drill_level != .root;
    }

    pub fn drillArtist(self: *const LibraryViewStack) []const u8 {
        return self.drill_artist_buf[0..self.drill_artist_len];
    }

    pub fn drillAlbum(self: *const LibraryViewStack) []const u8 {
        return self.drill_album_buf[0..self.drill_album_len];
    }

    pub fn drillFolder(self: *const LibraryViewStack) []const u8 {
        return self.drill_folder_buf[0..self.drill_folder_len];
    }

    pub fn drillGenre(self: *const LibraryViewStack) []const u8 {
        return self.drill_genre_buf[0..self.drill_genre_len];
    }

    pub fn modalGroupName(self: *const LibraryViewStack) []const u8 {
        return self.modal_group_name_buf[0..self.modal_group_name_len];
    }

    pub fn tabIndex(tab: library.BrowseTab) usize {
        return @min(@as(usize, @backingInt(tab)), library.browse_tab_count - 1);
    }

    pub fn currentOffset(self: *const LibraryViewStack, tab: library.BrowseTab) usize {
        if (self.isDrilled()) return self.drill_offset;
        return self.per_tab_offset[tabIndex(tab)];
    }

    pub fn setCurrentOffset(self: *LibraryViewStack, tab: library.BrowseTab, offset: usize) void {
        if (self.isDrilled()) {
            self.drill_offset = offset;
        } else {
            self.per_tab_offset[tabIndex(tab)] = offset;
        }
    }

    pub fn pagePrev(self: *LibraryViewStack, tab: library.BrowseTab, step: usize) usize {
        const s = @max(step, 1);
        const next = self.currentOffset(tab) -| s;
        self.setCurrentOffset(tab, next);
        return next;
    }

    pub fn pageNext(self: *LibraryViewStack, tab: library.BrowseTab, step: usize, total_items: usize) usize {
        const s = @max(step, 1);
        const cur = self.currentOffset(tab);
        if (total_items == 0) return cur;
        const candidate = cur +| s;
        if (candidate < total_items) {
            self.setCurrentOffset(tab, candidate);
            return candidate;
        }
        return cur;
    }

    pub fn pushArtist(self: *LibraryViewStack, artist: []const u8) void {
        const n = @min(artist.len, self.drill_artist_buf.len);
        @memcpy(self.drill_artist_buf[0..n], artist[0..n]);
        self.drill_artist_len = @intCast(n);
        self.drill_level = .artist_albums;
        self.drill_from_artist = true;
        self.drill_offset = 0;
        self.artist_albums_offset = 0;
    }

    pub fn pushAlbum(self: *LibraryViewStack, album: []const u8, from_artist: bool) void {
        if (from_artist) {
            self.artist_albums_offset = self.drill_offset;
        }
        const n = @min(album.len, self.drill_album_buf.len);
        @memcpy(self.drill_album_buf[0..n], album[0..n]);
        self.drill_album_len = @intCast(n);
        self.drill_from_artist = from_artist;
        self.drill_level = .album_tracks;
        self.drill_offset = 0;
    }

    pub fn pushFolder(self: *LibraryViewStack, folder: []const u8) void {
        const n = @min(folder.len, self.drill_folder_buf.len);
        @memcpy(self.drill_folder_buf[0..n], folder[0..n]);
        self.drill_folder_len = @intCast(n);
        self.drill_from_artist = false;
        self.drill_level = .folder_tracks;
        self.drill_offset = 0;
    }

    pub fn pushGenre(self: *LibraryViewStack, genre_name: []const u8) void {
        const n = @min(genre_name.len, self.drill_genre_buf.len);
        @memcpy(self.drill_genre_buf[0..n], genre_name[0..n]);
        self.drill_genre_len = @intCast(n);
        self.drill_from_artist = false;
        self.drill_level = .genre_tracks;
        self.drill_offset = 0;
    }

    pub fn pop(self: *LibraryViewStack) bool {
        switch (self.drill_level) {
            .root => return false,
            .artist_albums, .folder_tracks, .genre_tracks => {
                self.drill_level = .root;
                self.drill_from_artist = false;
                self.drill_offset = 0;
                return true;
            },
            .album_tracks => {
                if (self.drill_from_artist) {
                    self.drill_level = .artist_albums;
                    self.drill_offset = self.artist_albums_offset;
                } else {
                    self.drill_level = .root;
                    self.drill_offset = 0;
                }
                return true;
            },
        }
    }

    pub fn clearDrill(self: *LibraryViewStack) void {
        self.drill_level = .root;
        self.drill_from_artist = false;
        self.drill_offset = 0;
        self.artist_albums_offset = 0;
    }

    pub fn resetAll(self: *LibraryViewStack) void {
        self.per_tab_offset = @splat(0);
        self.clearDrill();
        self.clearModalGroup();
    }

    pub fn setModalGroup(self: *LibraryViewStack, kind: GroupTargetKind, name: []const u8, id: u16) void {
        self.modal_group_kind = kind;
        const n = @min(name.len, self.modal_group_name_buf.len);
        @memcpy(self.modal_group_name_buf[0..n], name[0..n]);
        self.modal_group_name_len = @intCast(n);
        self.modal_group_id = id;
    }

    pub fn clearModalGroup(self: *LibraryViewStack) void {
        self.modal_group_kind = .single_track;
        self.modal_group_name_len = 0;
        self.modal_group_id = 0;
    }

    pub fn formatBreadcrumb(self: *const LibraryViewStack, buf: []u8) []const u8 {
        var w = ui_gfx.fmt.SliceWriter.init(buf);
        switch (self.drill_level) {
            .root => return "",
            .artist_albums => {
                w.writeSlice("Artists > ");
                w.writeSlice(if (self.drill_artist_len > 0) self.drillArtist() else "Unknown Artist");
            },
            .album_tracks => {
                if (self.drill_from_artist and self.drill_artist_len > 0) {
                    w.writeSlice(self.drillArtist());
                    w.writeSlice(" > ");
                } else {
                    w.writeSlice("Albums > ");
                }
                w.writeSlice(if (self.drill_album_len > 0) self.drillAlbum() else "Unknown Album");
            },
            .folder_tracks => {
                w.writeSlice("Folders > ");
                w.writeSlice(if (self.drill_folder_len > 0) self.drillFolder() else "/");
            },
            .genre_tracks => {
                w.writeSlice("Genres > ");
                w.writeSlice(if (self.drill_genre_len > 0) self.drillGenre() else "Unknown");
            },
        }
        return w.written();
    }

    pub fn collectDrilledTrackIds(
        self: *const LibraryViewStack,
        lib: *const library.MusicLibrary,
        out_ids: []u32,
    ) usize {
        return switch (self.drill_level) {
            .root => 0,
            .artist_albums => lib.collectTracksByArtist(self.drillArtist(), out_ids),
            .album_tracks => blk: {
                if (!self.drill_from_artist) {
                    break :blk lib.collectTracksByAlbum(self.drillAlbum(), out_ids);
                }
                var all_album: [library.max_tracks]u32 = undefined;
                const n = lib.collectTracksByAlbum(self.drillAlbum(), &all_album);
                var kept: usize = 0;
                for (all_album[0..n]) |tid| {
                    if (kept >= out_ids.len) break;
                    if (lib.findTrack(tid)) |tr| {
                        if (std.mem.eql(u8, tr.artist(), self.drillArtist())) {
                            out_ids[kept] = tid;
                            kept += 1;
                        }
                    }
                }
                break :blk kept;
            },
            .folder_tracks => lib.collectTracksByFolder(self.drillFolder(), out_ids),
            .genre_tracks => lib.collectTracksByGenre(self.drillGenre(), out_ids),
        };
    }

    pub fn itemCount(self: *const LibraryViewStack, lib: *const library.MusicLibrary, tab: library.BrowseTab) usize {
        var ids: [library.max_tracks]u32 = undefined;
        var names: [library.max_tracks][]const u8 = undefined;
        return switch (self.drill_level) {
            .artist_albums => lib.collectUniqueAlbums(self.drillArtist(), &names),
            .album_tracks, .folder_tracks, .genre_tracks => self.collectDrilledTrackIds(lib, &ids),
            .root => switch (tab) {
                .artists => lib.collectUniqueArtists(&names),
                .albums => lib.collectUniqueAlbums(null, &names),
                .tracks => lib.collectMusicTracks(&ids),
                .genres => lib.collectUniqueGenres(&names),
                .folders => lib.collectUniqueFolders(&names),
                .cue_sheets => lib.cue_count,
                .playlists => lib.playlist_count,
                .favorites => lib.collectFavorites(&ids),
                .audiobooks => lib.collectAudiobooks(&ids),
            },
        };
    }

    pub fn jumpToLetter(self: *LibraryViewStack, lib: *const library.MusicLibrary, tab: library.BrowseTab, letter: u8) ?usize {
        var ids: [library.max_tracks]u32 = undefined;
        var names: [library.max_tracks][]const u8 = undefined;
        const idx_opt: ?usize = switch (self.drill_level) {
            .artist_albums => findLetterIndexInNames(names[0..lib.collectUniqueAlbums(self.drillArtist(), &names)], letter),
            .album_tracks, .folder_tracks, .genre_tracks => findLetterIndexInTrackIds(lib, ids[0..self.collectDrilledTrackIds(lib, &ids)], letter),
            .root => switch (tab) {
                .artists => findLetterIndexInNames(names[0..lib.collectUniqueArtists(&names)], letter),
                .albums => findLetterIndexInNames(names[0..lib.collectUniqueAlbums(null, &names)], letter),
                .genres => findLetterIndexInNames(names[0..lib.collectUniqueGenres(&names)], letter),
                .folders => findLetterIndexInNames(names[0..lib.collectUniqueFolders(&names)], letter),
                .tracks => findLetterIndexInTrackIds(lib, ids[0..lib.collectMusicTracks(&ids)], letter),
                .favorites => findLetterIndexInTrackIds(lib, ids[0..lib.collectFavorites(&ids)], letter),
                .audiobooks => findLetterIndexInTrackIds(lib, ids[0..lib.collectAudiobooks(&ids)], letter),
                .cue_sheets, .playlists => null,
            },
        };
        if (idx_opt) |idx| {
            self.setCurrentOffset(tab, idx);
        }
        return idx_opt;
    }

    pub fn collectModalTrackIds(
        self: *const LibraryViewStack,
        lib: *const library.MusicLibrary,
        fallback_track_id: u32,
        out_ids: []u32,
    ) usize {
        if (out_ids.len == 0) return 0;
        return switch (self.modal_group_kind) {
            .single_track => blk: {
                if (lib.findTrack(fallback_track_id) == null) break :blk 0;
                out_ids[0] = fallback_track_id;
                break :blk 1;
            },
            .artist => lib.collectTracksByArtist(self.modalGroupName(), out_ids),
            .album => lib.collectTracksByAlbum(self.modalGroupName(), out_ids),
            .folder => lib.collectTracksByFolder(self.modalGroupName(), out_ids),
            .genre => lib.collectTracksByGenre(self.modalGroupName(), out_ids),
            .cue_sheet => blk: {
                for (lib.cue_sheets[0..lib.cue_count]) |*c| {
                    if (c.id == self.modal_group_id) {
                        const n = @min(c.track_count, out_ids.len);
                        @memcpy(out_ids[0..n], c.tracks()[0..n]);
                        break :blk n;
                    }
                }
                break :blk 0;
            },
            .playlist => blk: {
                if (lib.findPlaylist(self.modal_group_id)) |pl| {
                    const n = @min(pl.track_count, out_ids.len);
                    @memcpy(out_ids[0..n], pl.tracks()[0..n]);
                    break :blk n;
                }
                break :blk 0;
            },
        };
    }
};

pub fn collectGroupTrackIds(
    lib: *const library.MusicLibrary,
    kind: GroupTargetKind,
    name: []const u8,
    id: u16,
    out_ids: []u32,
) usize {
    if (out_ids.len == 0) return 0;
    return switch (kind) {
        .single_track => 0,
        .artist => lib.collectTracksByArtist(name, out_ids),
        .album => lib.collectTracksByAlbum(name, out_ids),
        .folder => lib.collectTracksByFolder(name, out_ids),
        .genre => lib.collectTracksByGenre(name, out_ids),
        .cue_sheet => blk: {
            for (lib.cue_sheets[0..lib.cue_count]) |*c| {
                if (c.id == id) {
                    const n = @min(c.track_count, out_ids.len);
                    @memcpy(out_ids[0..n], c.tracks()[0..n]);
                    break :blk n;
                }
            }
            break :blk 0;
        },
        .playlist => blk: {
            if (lib.findPlaylist(id)) |pl| {
                const n = @min(pl.track_count, out_ids.len);
                @memcpy(out_ids[0..n], pl.tracks()[0..n]);
                break :blk n;
            }
            break :blk 0;
        },
    };
}

fn firstLetterBucket(s: []const u8) u8 {
    if (s.len == 0) return '#';
    const c = std.ascii.toUpper(s[0]);
    if (c >= 'A' and c <= 'Z') return c;
    return '#';
}

pub fn findLetterIndexInNames(names: []const []const u8, letter: u8) ?usize {
    const target = std.ascii.toUpper(letter);
    var fallback: ?usize = null;
    for (names, 0..) |name, i| {
        const b = firstLetterBucket(name);
        if (b == target) return i;
        if (target >= 'A' and target <= 'Z' and b > target and fallback == null) {
            fallback = i;
        }
    }
    return fallback;
}

pub fn findLetterIndexInTrackIds(lib: *const library.MusicLibrary, ids: []const u32, letter: u8) ?usize {
    const target = std.ascii.toUpper(letter);
    var fallback: ?usize = null;
    for (ids, 0..) |tid, i| {
        const tr = lib.findTrack(tid) orelse continue;
        const b = firstLetterBucket(tr.title());
        if (b == target) return i;
        if (target >= 'A' and target <= 'Z' and b > target and fallback == null) {
            fallback = i;
        }
    }
    return fallback;
}

test "LibraryViewStack tracks per-tab offsets, drill-down stack, A-Z jump, and whole-group ids" {
    var nav: LibraryViewStack = .{};
    try std.testing.expectEqual(@as(usize, 12), nav.pageNext(.tracks, 12, 30));
    try std.testing.expectEqual(@as(usize, 0), nav.currentOffset(.artists));
    try std.testing.expectEqual(@as(usize, 12), nav.currentOffset(.tracks));

    nav.pushArtist("Pink Floyd");
    try std.testing.expectEqual(DrillLevel.artist_albums, nav.drill_level);
    nav.pushAlbum("DSOTM", true);
    try std.testing.expectEqual(DrillLevel.album_tracks, nav.drill_level);
    var bbuf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Pink Floyd > DSOTM", nav.formatBreadcrumb(&bbuf));
    try std.testing.expect(nav.pop());
    try std.testing.expectEqual(DrillLevel.artist_albums, nav.drill_level);
    try std.testing.expect(nav.pop());
    try std.testing.expectEqual(DrillLevel.root, nav.drill_level);
    try std.testing.expectEqual(@as(usize, 12), nav.currentOffset(.tracks));

    const names = [_][]const u8{ "1979", "Alpha", "Beta", "Miles", "Zappa" };
    try std.testing.expectEqual(@as(?usize, 0), findLetterIndexInNames(&names, '#'));
    try std.testing.expectEqual(@as(?usize, 3), findLetterIndexInNames(&names, 'M'));
    try std.testing.expectEqual(@as(?usize, 4), findLetterIndexInNames(&names, 'Q'));

    var lib = library.MusicLibrary.init();
    try lib.addTrack(.{ .id = 1, .title = "A", .artist = "Pink Floyd", .album = "DSOTM", .folder = "/MUSIC/PF" });
    try lib.addTrack(.{ .id = 2, .title = "B", .artist = "Pink Floyd", .album = "DSOTM", .folder = "/MUSIC/PF" });
    nav.setModalGroup(.album, "DSOTM", 0);
    var ids: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), nav.collectModalTrackIds(&lib, 1, &ids));
}
