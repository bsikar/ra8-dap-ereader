//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-allocation music library index for the DAP app.
//! Supports Artist, Album, Track, Folder, CUE sheet, Playlist, and Audiobook
//! views with bounded fixed-capacity storage and resume bookmark tracking.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const board = @import("board");
const copyBounded = ui_gfx.copyUtf8Bounded;

pub const max_tracks: usize = 256;
pub const max_indexed_tracks: usize = 16_384;
pub const max_cue_sheets: usize = 16;
pub const max_cue_tracks: usize = 16;
pub const max_playlists: usize = 12;
pub const max_playlist_entries: usize = 32;
pub const max_title_len: usize = 64;
pub const max_name_len: usize = 48;
pub const max_path_len: usize = 96;

pub const browse_tab_count: usize = 9;
pub const BrowseTab = enum(u8) {
    artists,
    albums,
    tracks,
    genres,
    folders,
    cue_sheets,
    playlists,
    favorites,
    audiobooks,

    pub fn label(self: BrowseTab) []const u8 {
        return switch (self) {
            .artists => "Artists",
            .albums => "Albums",
            .tracks => "Tracks",
            .genres => "Genres",
            .folders => "Folders",
            .cue_sheets => "CUE Sheets",
            .playlists => "Playlists",
            .favorites => "Favorites",
            .audiobooks => "Audiobooks",
        };
    }

    pub fn next(self: BrowseTab) BrowseTab {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % browse_tab_count));
    }

    pub fn prev(self: BrowseTab) BrowseTab {
        return @fromBackingInt(@intCast((@backingInt(self) + (browse_tab_count - 1)) % browse_tab_count));
    }
};

pub const Codec = enum(u8) {
    flac,
    alac,
    wav,
    aiff,
    dsd64,
    dsd128,
    dsd256,
    dsd512,
    mp3,
    aac,
    opus,
    ogg,

    pub fn label(self: Codec) []const u8 {
        return switch (self) {
            .flac => "FLAC",
            .alac => "ALAC",
            .wav => "WAV",
            .aiff => "AIFF",
            .dsd64 => "DSD64",
            .dsd128 => "DSD128",
            .dsd256 => "DSD256",
            .dsd512 => "DSD512",
            .mp3 => "MP3",
            .aac => "AAC",
            .opus => "OPUS",
            .ogg => "OGG",
        };
    }

    pub fn isDsd(self: Codec) bool {
        return switch (self) {
            .dsd64, .dsd128, .dsd256, .dsd512 => true,
            else => false,
        };
    }

    pub fn isLossless(self: Codec) bool {
        return switch (self) {
            .flac, .alac, .wav, .aiff, .dsd64, .dsd128, .dsd256, .dsd512 => true,
            else => false,
        };
    }
};

pub const TrackSpec = struct {
    id: u32,
    title: []const u8,
    artist: []const u8,
    album: []const u8,
    folder: []const u8 = "/Music",
    codec: Codec = .flac,
    sample_rate_hz: u32 = 44_100,
    bit_depth: u8 = 16,
    duration_ms: u32 = 180_000,
    track_no: u16 = 1,
    disc_no: u8 = 1,
    genre: []const u8 = "",
    cue_offset_ms: u32 = 0,
    cue_end_ms: u32 = 0,
    file_size_bytes: u32 = 0,
    bitrate_kbps: u32 = 0,
    has_cover_art: bool = false,
    is_audiobook: bool = false,
    is_favorite: bool = false,
    resume_position_ms: u32 = 0,
    chapter_index: u16 = 0,
    chapter_count: u16 = 0,
    replay_gain: board.audio_dsp_pro.ReplayGainTags = .{},
};

pub const TrackMeta = struct {
    id: u32 = 0,
    title_buf: [max_title_len]u8 = @splat(0),
    title_len: u8 = 0,
    artist_buf: [max_name_len]u8 = @splat(0),
    artist_len: u8 = 0,
    album_buf: [max_name_len]u8 = @splat(0),
    album_len: u8 = 0,
    folder_buf: [max_path_len]u8 = @splat(0),
    folder_len: u8 = 0,
    codec: Codec = .flac,
    sample_rate_hz: u32 = 44_100,
    bit_depth: u8 = 16,
    duration_ms: u32 = 0,
    track_no: u16 = 1,
    disc_no: u8 = 1,
    genre_buf: [24]u8 = @splat(0),
    genre_len: u8 = 0,
    cue_offset_ms: u32 = 0,
    cue_end_ms: u32 = 0,
    file_size_bytes: u32 = 0,
    bitrate_kbps: u32 = 0,
    has_cover_art: bool = false,
    is_audiobook: bool = false,
    is_favorite: bool = false,
    resume_position_ms: u32 = 0,
    chapter_index: u16 = 0,
    chapter_count: u16 = 0,
    replay_gain: board.audio_dsp_pro.ReplayGainTags = .{},

    pub fn init(spec: TrackSpec) TrackMeta {
        var meta: TrackMeta = .{
            .id = spec.id,
            .codec = spec.codec,
            .sample_rate_hz = spec.sample_rate_hz,
            .bit_depth = if (spec.codec.isDsd()) 1 else spec.bit_depth,
            .duration_ms = spec.duration_ms,
            .track_no = spec.track_no,
            .disc_no = spec.disc_no,
            .cue_offset_ms = spec.cue_offset_ms,
            .cue_end_ms = spec.cue_end_ms,
            .file_size_bytes = spec.file_size_bytes,
            .bitrate_kbps = spec.bitrate_kbps,
            .has_cover_art = spec.has_cover_art,
            .is_audiobook = spec.is_audiobook,
            .is_favorite = spec.is_favorite,
            .resume_position_ms = @min(spec.resume_position_ms, spec.duration_ms),
            .chapter_index = if (spec.chapter_count > 0) @min(spec.chapter_index, spec.chapter_count - 1) else spec.chapter_index,
            .chapter_count = spec.chapter_count,
            .replay_gain = spec.replay_gain,
        };
        meta.title_len = copyBounded(max_title_len, &meta.title_buf, spec.title);
        meta.artist_len = copyBounded(max_name_len, &meta.artist_buf, spec.artist);
        meta.album_len = copyBounded(max_name_len, &meta.album_buf, spec.album);
        meta.folder_len = copyBounded(max_path_len, &meta.folder_buf, spec.folder);
        meta.genre_len = copyBounded(24, &meta.genre_buf, spec.genre);
        return meta;
    }

    pub fn genre(self: *const TrackMeta) []const u8 {
        return self.genre_buf[0..self.genre_len];
    }

    pub fn isVirtualCue(self: *const TrackMeta) bool {
        return self.cue_end_ms > self.cue_offset_ms;
    }

    pub fn title(self: *const TrackMeta) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn artist(self: *const TrackMeta) []const u8 {
        return self.artist_buf[0..self.artist_len];
    }

    pub fn album(self: *const TrackMeta) []const u8 {
        return self.album_buf[0..self.album_len];
    }

    pub fn folder(self: *const TrackMeta) []const u8 {
        return self.folder_buf[0..self.folder_len];
    }

    pub fn progressPercent(self: *const TrackMeta) u8 {
        if (self.duration_ms == 0) return 0;
        const pct: u64 = (@as(u64, self.resume_position_ms) * 100) / @as(u64, self.duration_ms);
        return @intCast(@min(pct, 100));
    }

    pub fn formatBadgeWithSep(self: *const TrackMeta, sep: []const u8, out: []u8) []const u8 {
        var pos: usize = 0;
        if (!appendSlice(out, &pos, self.codec.label())) return out[0..0];
        if (!appendSlice(out, &pos, sep)) return out[0..0];
        if (self.codec.isDsd()) {
            if (!appendUint(out, &pos, self.sample_rate_hz / 1_000_000)) return out[0..0];
            if (!appendSlice(out, &pos, ".")) return out[0..0];
            if (!appendUint(out, &pos, (self.sample_rate_hz % 1_000_000) / 100_000)) return out[0..0];
            if (!appendSlice(out, &pos, "MHz/1-bit")) return out[0..0];
        } else {
            const khz_whole = self.sample_rate_hz / 1000;
            const khz_frac = (self.sample_rate_hz % 1000) / 100;
            if (!appendUint(out, &pos, khz_whole)) return out[0..0];
            if (khz_frac != 0) {
                if (!appendSlice(out, &pos, ".")) return out[0..0];
                if (!appendUint(out, &pos, khz_frac)) return out[0..0];
            }
            if (!appendSlice(out, &pos, "kHz/")) return out[0..0];
            if (!appendUint(out, &pos, self.bit_depth)) return out[0..0];
            if (!appendSlice(out, &pos, "-bit")) return out[0..0];
        }
        return out[0..pos];
    }

    pub fn formatBadge(self: *const TrackMeta, out: []u8) []const u8 {
        return self.formatBadgeWithSep(" ", out);
    }

    /// Computes real average bitrate in kbps for compressed tracks, falling back to
    /// uncompressed stream rate only for PCM (`WAV`/`AIFF`) and 1-bit `DSD` (RA8FW-2373).
    pub fn estimatedBitrateKbps(self: *const TrackMeta, channels: u8) u32 {
        if (self.bitrate_kbps > 0) return self.bitrate_kbps;
        if (self.file_size_bytes > 0 and self.duration_ms > 0) {
            const real_kbps: u64 = (@as(u64, self.file_size_bytes) * 8) / @as(u64, self.duration_ms);
            if (real_kbps > 0) return @intCast(@min(real_kbps, std.math.maxInt(u32)));
        }
        if (self.codec == .wav or self.codec == .aiff or self.codec.isDsd()) {
            const ch: u64 = if (channels > 0) channels else 2;
            const bps: u64 = if (self.codec.isDsd()) 1 else @max(@as(u64, self.bit_depth), 1);
            const kbps: u64 = (@as(u64, self.sample_rate_hz) * bps * ch) / 1000;
            return @intCast(@min(kbps, std.math.maxInt(u32)));
        }
        return 0;
    }
};

pub const CueSheet = struct {
    id: u16 = 0,
    title_buf: [max_name_len]u8 = @splat(0),
    title_len: u8 = 0,
    path_buf: [max_path_len]u8 = @splat(0),
    path_len: u8 = 0,
    track_ids: [max_cue_tracks]u32 = @splat(0),
    track_count: u8 = 0,

    pub fn title(self: *const CueSheet) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn path(self: *const CueSheet) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn tracks(self: *const CueSheet) []const u32 {
        return self.track_ids[0..self.track_count];
    }
};

pub const Playlist = struct {
    id: u16 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    track_ids: [max_playlist_entries]u32 = @splat(0),
    track_count: u8 = 0,

    pub fn name(self: *const Playlist) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn tracks(self: *const Playlist) []const u32 {
        return self.track_ids[0..self.track_count];
    }

    pub fn appendTrack(self: *Playlist, track_id: u32) error{PlaylistFull}!void {
        if (self.track_count >= max_playlist_entries) return error.PlaylistFull;
        self.track_ids[self.track_count] = track_id;
        self.track_count += 1;
    }

    pub fn removeAt(self: *Playlist, index: usize) error{OutOfRange}!void {
        if (index >= self.track_count) return error.OutOfRange;
        var i: usize = index;
        while (i + 1 < self.track_count) : (i += 1) {
            self.track_ids[i] = self.track_ids[i + 1];
        }
        self.track_count -= 1;
    }

    pub fn clear(self: *Playlist) void {
        self.track_count = 0;
    }
};

pub const LibraryError = error{
    LibraryFull,
    DuplicateId,
    NotFound,
    CueSheetFull,
    PlaylistFull,
};

pub const MusicLibrary = struct {
    tracks: [max_tracks]TrackMeta = @splat(.{}),
    external_tracks: ?[]TrackMeta = null,
    track_count: usize = 0,
    cue_sheets: [max_cue_sheets]CueSheet = @splat(.{}),
    cue_count: usize = 0,
    playlists: [max_playlists]Playlist = @splat(.{}),
    playlist_count: usize = 0,

    pub fn init() MusicLibrary {
        return .{};
    }

    /// Attaches an external SDRAM-backed track buffer (e.g. `>= 16,384` tracks).
    pub fn attachExternalStore(self: *MusicLibrary, buf: []TrackMeta) void {
        const keep = @min(self.track_count, buf.len);
        const src = self.trackSlice();
        if (keep > 0) @memcpy(buf[0..keep], src[0..keep]);
        self.external_tracks = buf;
        self.track_count = keep;
    }

    pub fn capacity(self: *const MusicLibrary) usize {
        return if (self.external_tracks) |ext| ext.len else max_tracks;
    }

    pub fn trackSlice(self: *const MusicLibrary) []const TrackMeta {
        const base: []const TrackMeta = if (self.external_tracks) |ext| ext else &self.tracks;
        return base[0..@min(self.track_count, base.len)];
    }

    pub fn trackSliceMut(self: *MusicLibrary) []TrackMeta {
        const base: []TrackMeta = if (self.external_tracks) |ext| ext else &self.tracks;
        return base[0..@min(self.track_count, base.len)];
    }

    pub fn clearTracks(self: *MusicLibrary) void {
        self.track_count = 0;
    }

    pub fn clearCueSheets(self: *MusicLibrary) void {
        self.cue_count = 0;
    }

    pub fn clearPlaylists(self: *MusicLibrary) void {
        self.playlist_count = 0;
    }

    pub fn appendRawTrack(self: *MusicLibrary, meta: TrackMeta) LibraryError!void {
        const cap = self.capacity();
        if (self.track_count >= cap) return error.LibraryFull;
        if (self.external_tracks) |ext| {
            ext[self.track_count] = meta;
        } else {
            self.tracks[self.track_count] = meta;
        }
        self.track_count += 1;
    }

    pub fn addTrack(self: *MusicLibrary, spec: TrackSpec) LibraryError!void {
        if (self.findTrack(spec.id) != null) return error.DuplicateId;
        try self.appendRawTrack(TrackMeta.init(spec));
    }

    pub fn findTrack(self: *const MusicLibrary, track_id: u32) ?*const TrackMeta {
        for (self.trackSlice()) |*t| {
            if (t.id == track_id) return t;
        }
        return null;
    }

    pub fn findTrackMut(self: *MusicLibrary, track_id: u32) ?*TrackMeta {
        for (self.trackSliceMut()) |*t| {
            if (t.id == track_id) return t;
        }
        return null;
    }

    pub fn addCueSheet(
        self: *MusicLibrary,
        id: u16,
        title_str: []const u8,
        path_str: []const u8,
        track_ids: []const u32,
    ) LibraryError!void {
        for (self.cue_sheets[0..self.cue_count]) |*c| {
            if (c.id == id) return error.DuplicateId;
        }
        if (self.cue_count >= max_cue_sheets) return error.CueSheetFull;
        var cue: CueSheet = .{ .id = id };
        cue.title_len = copyBounded(max_name_len, &cue.title_buf, title_str);
        cue.path_len = copyBounded(max_path_len, &cue.path_buf, path_str);
        const n = @min(track_ids.len, max_cue_tracks);
        @memcpy(cue.track_ids[0..n], track_ids[0..n]);
        cue.track_count = @intCast(n);
        self.cue_sheets[self.cue_count] = cue;
        self.cue_count += 1;
    }

    pub fn createPlaylist(self: *MusicLibrary, id: u16, name_str: []const u8) LibraryError!*Playlist {
        for (self.playlists[0..self.playlist_count]) |*pl| {
            if (pl.id == id) return error.DuplicateId;
        }
        if (self.playlist_count >= max_playlists) return error.PlaylistFull;
        var pl: Playlist = .{ .id = id };
        pl.name_len = copyBounded(max_name_len, &pl.name_buf, name_str);
        self.playlists[self.playlist_count] = pl;
        self.playlist_count += 1;
        return &self.playlists[self.playlist_count - 1];
    }

    pub fn findPlaylist(self: *const MusicLibrary, id: u16) ?*const Playlist {
        for (self.playlists[0..self.playlist_count]) |*pl| {
            if (pl.id == id) return pl;
        }
        return null;
    }

    pub fn findPlaylistMut(self: *MusicLibrary, id: u16) ?*Playlist {
        for (self.playlists[0..self.playlist_count]) |*pl| {
            if (pl.id == id) return pl;
        }
        return null;
    }

    pub fn deletePlaylist(self: *MusicLibrary, id: u16) bool {
        for (0..self.playlist_count) |i| {
            if (self.playlists[i].id == id) {
                var j = i;
                while (j + 1 < self.playlist_count) : (j += 1) self.playlists[j] = self.playlists[j + 1];
                self.playlist_count -= 1;
                return true;
            }
        }
        return false;
    }

    pub fn collectUniqueArtists(self: *const MusicLibrary, out: [][]const u8) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (t.is_audiobook) continue;
            const art = t.artist();
            if (!containsSlice(out[0..count], art) and count < out.len) {
                out[count] = art;
                count += 1;
            }
        }
        return count;
    }

    pub fn collectUniqueAlbums(
        self: *const MusicLibrary,
        artist_filter: ?[]const u8,
        out: [][]const u8,
    ) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (t.is_audiobook) continue;
            if (artist_filter) |af| {
                if (!std.mem.eql(u8, t.artist(), af)) continue;
            }
            const alb = t.album();
            if (!containsSlice(out[0..count], alb) and count < out.len) {
                out[count] = alb;
                count += 1;
            }
        }
        return count;
    }

    pub fn collectUniqueFolders(self: *const MusicLibrary, out: [][]const u8) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            const fld = t.folder();
            if (!containsSlice(out[0..count], fld) and count < out.len) {
                out[count] = fld;
                count += 1;
            }
        }
        return count;
    }

    pub fn albumHasMultipleDiscs(self: *const MusicLibrary, album_name: []const u8) bool {
        var first_disc: ?u8 = null;
        for (self.trackSlice()) |*t| {
            if (!std.mem.eql(u8, t.album(), album_name)) continue;
            const d = if (t.disc_no == 0) 1 else t.disc_no;
            if (d > 1) return true;
            if (first_disc) |fd| {
                if (fd != d) return true;
            } else first_disc = d;
        }
        return false;
    }

    fn trackComesBefore(self: *const MusicLibrary, a_id: u32, b_id: u32, group_by_album: bool) bool {
        const a = self.findTrack(a_id) orelse return false;
        const b = self.findTrack(b_id) orelse return true;
        if (group_by_album) {
            const ord = std.mem.order(u8, a.album(), b.album());
            if (ord != .eq) return ord == .lt;
        }
        const ad = if (a.disc_no == 0) 1 else a.disc_no;
        const bd = if (b.disc_no == 0) 1 else b.disc_no;
        if (ad != bd) return ad < bd;
        if (a.track_no != b.track_no) return a.track_no < b.track_no;
        return a.id < b.id;
    }

    fn sortTrackIds(self: *const MusicLibrary, ids: []u32, group_by_album: bool) void {
        var i: usize = 1;
        while (i < ids.len) : (i += 1) {
            const key = ids[i];
            var j = i;
            while (j > 0 and self.trackComesBefore(key, ids[j - 1], group_by_album)) : (j -= 1) {
                ids[j] = ids[j - 1];
            }
            ids[j] = key;
        }
    }

    pub fn collectTracksByArtist(self: *const MusicLibrary, artist_name: []const u8, out: []u32) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (!t.is_audiobook and std.mem.eql(u8, t.artist(), artist_name) and count < out.len) {
                out[count] = t.id;
                count += 1;
            }
        }
        self.sortTrackIds(out[0..count], true);
        return count;
    }

    pub fn collectTracksByAlbum(self: *const MusicLibrary, album_name: []const u8, out: []u32) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (std.mem.eql(u8, t.album(), album_name) and count < out.len) {
                out[count] = t.id;
                count += 1;
            }
        }
        self.sortTrackIds(out[0..count], false);
        return count;
    }

    pub fn collectTracksByFolder(self: *const MusicLibrary, folder_path: []const u8, out: []u32) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (std.mem.eql(u8, t.folder(), folder_path) and count < out.len) {
                out[count] = t.id;
                count += 1;
            }
        }
        self.sortTrackIds(out[0..count], false);
        return count;
    }

    pub fn collectAudiobooks(self: *const MusicLibrary, out: []u32) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (t.is_audiobook and count < out.len) {
                out[count] = t.id;
                count += 1;
            }
        }
        self.sortTrackIds(out[0..count], false);
        return count;
    }

    pub fn collectMusicTracks(self: *const MusicLibrary, out: []u32) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (!t.is_audiobook and count < out.len) {
                out[count] = t.id;
                count += 1;
            }
        }
        return count;
    }

    pub fn collectUniqueGenres(self: *const MusicLibrary, out: [][]const u8) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            const g = t.genre();
            if (g.len == 0) continue;
            if (!containsSlice(out[0..count], g) and count < out.len) {
                out[count] = g;
                count += 1;
            }
        }
        return count;
    }

    pub fn collectTracksByGenre(self: *const MusicLibrary, genre_name: []const u8, out: []u32) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (std.ascii.eqlIgnoreCase(t.genre(), genre_name) and count < out.len) {
                out[count] = t.id;
                count += 1;
            }
        }
        self.sortTrackIds(out[0..count], true);
        return count;
    }

    pub fn collectFavorites(self: *const MusicLibrary, out: []u32) usize {
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (t.is_favorite and count < out.len) {
                out[count] = t.id;
                count += 1;
            }
        }
        return count;
    }

    pub fn toggleFavorite(self: *MusicLibrary, track_id: u32) ?bool {
        const tr = self.findTrackMut(track_id) orelse return null;
        tr.is_favorite = !tr.is_favorite;
        return tr.is_favorite;
    }

    pub fn setFavorite(self: *MusicLibrary, track_id: u32, fav: bool) bool {
        const tr = self.findTrackMut(track_id) orelse return false;
        tr.is_favorite = fav;
        return true;
    }

    pub fn searchTracks(self: *const MusicLibrary, query: []const u8, out: []u32) usize {
        if (query.len == 0) return self.collectMusicTracks(out);
        var count: usize = 0;
        for (self.trackSlice()) |*t| {
            if (count >= out.len) break;
            if (containsIgnoreCase(t.title(), query) or
                containsIgnoreCase(t.artist(), query) or
                containsIgnoreCase(t.album(), query) or
                containsIgnoreCase(t.genre(), query))
            {
                out[count] = t.id;
                count += 1;
            }
        }
        return count;
    }

    pub fn saveAudiobookBookmark(
        self: *MusicLibrary,
        track_id: u32,
        position_ms: u32,
        chapter_index: u16,
    ) LibraryError!void {
        const track = self.findTrackMut(track_id) orelse return error.NotFound;
        track.resume_position_ms = @min(position_ms, track.duration_ms);
        if (track.chapter_count > 0) {
            track.chapter_index = @min(chapter_index, track.chapter_count - 1);
        } else {
            track.chapter_index = chapter_index;
        }
    }
};

fn appendSlice(out: []u8, pos: *usize, s: []const u8) bool {
    if (s.len > out.len - pos.*) return false;
    @memcpy(out[pos.*..][0..s.len], s);
    pos.* += s.len;
    return true;
}

fn appendUint(out: []u8, pos: *usize, val: u64) bool {
    var tmp: [20]u8 = undefined;
    var v = val;
    var i: usize = tmp.len;
    if (v == 0) return appendSlice(out, pos, "0");
    while (v > 0) : (v /= 10) {
        i -= 1;
        tmp[i] = @intCast('0' + (v % 10));
    }
    return appendSlice(out, pos, tmp[i..]);
}

fn containsSlice(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "music library browse tabs, deduplication, cue, playlist, and audiobook resume" {
    var lib = MusicLibrary.init();
    try lib.addTrack(.{
        .id = 1,
        .title = "So What",
        .artist = "Miles Davis",
        .album = "Kind of Blue",
        .folder = "/Music/Jazz",
        .codec = .flac,
        .sample_rate_hz = 192_000,
        .bit_depth = 24,
        .duration_ms = 562_000,
        .has_cover_art = true,
    });
    try lib.addTrack(.{
        .id = 2,
        .title = "Freddie Freeloader",
        .artist = "Miles Davis",
        .album = "Kind of Blue",
        .folder = "/Music/Jazz",
        .codec = .dsd256,
        .sample_rate_hz = 11_289_600,
        .bit_depth = 1,
        .duration_ms = 586_000,
    });
    try lib.addTrack(.{
        .id = 3,
        .title = "Dune",
        .artist = "Frank Herbert",
        .album = "Dune Unabridged",
        .folder = "/Audiobooks/SciFi",
        .codec = .opus,
        .sample_rate_hz = 48_000,
        .bit_depth = 16,
        .duration_ms = 3_600_000,
        .is_audiobook = true,
        .chapter_count = 24,
    });

    try std.testing.expectError(error.DuplicateId, lib.addTrack(.{
        .id = 1,
        .title = "Dup",
        .artist = "X",
        .album = "Y",
    }));

    var artists: [8][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), lib.collectUniqueArtists(&artists));
    try std.testing.expectEqualStrings("Miles Davis", artists[0]);

    var albums: [8][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), lib.collectUniqueAlbums("Miles Davis", &albums));
    try std.testing.expectEqualStrings("Kind of Blue", albums[0]);

    var folders: [8][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), lib.collectUniqueFolders(&folders));

    try lib.addCueSheet(10, "Kind of Blue (SACD)", "/Music/Jazz/kob.cue", &.{ 1, 2 });
    try std.testing.expectEqual(@as(usize, 1), lib.cue_count);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, lib.cue_sheets[0].tracks());

    const pl = try lib.createPlaylist(1, "Late Night");
    try pl.appendTrack(1);
    try pl.appendTrack(2);
    try pl.removeAt(0);
    const found_pl = lib.findPlaylist(1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u32, &.{2}, found_pl.tracks());

    try lib.saveAudiobookBookmark(3, 1_800_000, 12);
    const ab = lib.findTrack(3) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 50), ab.progressPercent());
    try std.testing.expectEqual(@as(u16, 12), ab.chapter_index);

    var badge_buf: [32]u8 = undefined;
    const flac_tr = lib.findTrack(1) orelse return error.TestUnexpectedResult;
    const dsd_tr = lib.findTrack(2) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("FLAC 192kHz/24-bit", flac_tr.formatBadge(&badge_buf));
    try std.testing.expectEqualStrings("DSD256 11.2MHz/1-bit", dsd_tr.formatBadge(&badge_buf));
}

test "music library covers all browse tabs, capacity limits, fractional kHz badges, and folder/audiobook queries" {
    try std.testing.expectEqual(BrowseTab.albums, BrowseTab.artists.next());
    try std.testing.expectEqual(BrowseTab.audiobooks, BrowseTab.artists.prev());
    try std.testing.expectEqualStrings("CUE Sheets", BrowseTab.cue_sheets.label());

    var lib = MusicLibrary.init();
    try lib.addTrack(.{
        .id = 100,
        .title = "Autumn Leaves",
        .artist = "Bill Evans",
        .album = "Portrait in Jazz",
        .folder = "/Music/BillEvans",
        .codec = .alac,
        .sample_rate_hz = 44_100,
        .bit_depth = 16,
        .duration_ms = 360_000,
    });
    try lib.addTrack(.{
        .id = 101,
        .title = "Track 2",
        .artist = "Bill Evans",
        .album = "Portrait in Jazz",
        .folder = "/Music/BillEvans",
        .codec = .dsd512,
        .sample_rate_hz = 22_579_200,
        .duration_ms = 240_000,
    });
    try lib.addTrack(.{
        .id = 102,
        .title = "Hyperion",
        .artist = "Dan Simmons",
        .album = "Hyperion",
        .folder = "/Audiobooks",
        .codec = .mp3,
        .sample_rate_hz = 48_000,
        .bit_depth = 16,
        .duration_ms = 100_000,
        .is_audiobook = true,
        .chapter_count = 10,
    });

    var badge: [32]u8 = undefined;
    const tr100 = lib.findTrack(100) orelse return error.TestUnexpectedResult;
    const tr101 = lib.findTrack(101) orelse return error.TestUnexpectedResult;
    const tr102 = lib.findTrack(102) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ALAC 44.1kHz/16-bit", tr100.formatBadge(&badge));
    try std.testing.expect(tr101.codec.isLossless());
    try std.testing.expect(!tr102.codec.isLossless());

    var ids: [8]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), lib.collectTracksByArtist("Bill Evans", &ids));
    try std.testing.expectEqual(@as(usize, 2), lib.collectTracksByFolder("/Music/BillEvans", &ids));
    try std.testing.expectEqual(@as(usize, 1), lib.collectAudiobooks(&ids));
    try std.testing.expectEqual(@as(u32, 102), ids[0]);
    try std.testing.expectEqual(@as(usize, 2), lib.collectMusicTracks(&ids));

    // Bookmark clamps past duration and chapter_count - 1.
    try lib.saveAudiobookBookmark(102, 999_999, 50);
    const tr102_after = lib.findTrack(102) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 100), tr102_after.progressPercent());
    try std.testing.expectEqual(@as(u16, 9), tr102_after.chapter_index);
    try std.testing.expectError(error.NotFound, lib.saveAudiobookBookmark(999, 0, 0));

    const pl = try lib.createPlaylist(5, "Favorites");
    try std.testing.expectError(error.OutOfRange, pl.removeAt(0));
    try pl.appendTrack(100);
    pl.clear();
    try std.testing.expectEqual(@as(usize, 0), pl.tracks().len);
}

test "dap library fault injection: full capacities, duplicate IDs, chapter clamp, and tiny buffers" {
    var lib = MusicLibrary.init();
    // Chapter index clamped on init when exceeding chapter_count, zero duration gives 0% progress.
    const long_title: [100]u8 = @splat('T');
    const long_artist: [80]u8 = @splat('A');
    const long_album: [80]u8 = @splat('B');
    try lib.addTrack(.{
        .id = 1,
        .title = &long_title,
        .artist = &long_artist,
        .album = &long_album,
        .duration_ms = 0,
        .resume_position_ms = 500,
        .is_audiobook = true,
        .chapter_index = 99,
        .chapter_count = 5,
    });
    const t1 = lib.findTrack(1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, max_title_len), t1.title().len);
    try std.testing.expectEqual(@as(u16, 4), t1.chapter_index);
    try std.testing.expectEqual(@as(u8, 0), t1.progressPercent());
    var tiny: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), t1.formatBadge(&tiny).len);

    // Duplicate track and LibraryFull.
    try std.testing.expectError(error.DuplicateId, lib.addTrack(.{ .id = 1, .title = "Dup", .artist = "A", .album = "B" }));
    for (2..max_tracks + 1) |i| {
        try lib.addTrack(.{ .id = @intCast(i), .title = "Track", .artist = "Art", .album = "Alb" });
    }
    try std.testing.expectError(error.LibraryFull, lib.addTrack(.{ .id = 999, .title = "Full", .artist = "A", .album = "B" }));
    try std.testing.expectError(error.NotFound, lib.saveAudiobookBookmark(999, 10, 0));

    // CUE sheet duplicate checked before CueSheetFull.
    for (0..max_cue_sheets) |i| {
        try lib.addCueSheet(@intCast(i + 1), "Cue", "/Music/c.cue", &.{1});
    }
    try std.testing.expectError(error.DuplicateId, lib.addCueSheet(1, "Dup", "/c.cue", &.{}));
    try std.testing.expectError(error.CueSheetFull, lib.addCueSheet(99, "Over", "/c.cue", &.{}));

    // Playlist capacity, removeAt OOB, and DuplicateId before PlaylistFull.
    var pl = try lib.createPlaylist(1, "Fav");
    for (0..max_playlist_entries) |i| {
        try pl.appendTrack(@intCast(i + 1));
    }
    try std.testing.expectError(error.PlaylistFull, pl.appendTrack(999));
    try std.testing.expectError(error.OutOfRange, pl.removeAt(max_playlist_entries));
    for (2..max_playlists + 1) |i| {
        _ = try lib.createPlaylist(@intCast(i), "P");
    }
    try std.testing.expectError(error.DuplicateId, lib.createPlaylist(1, "Dup"));
    try std.testing.expectError(error.PlaylistFull, lib.createPlaylist(99, "Over"));

    // Zero-length collector output buffers return 0 without OOB.
    var empty_names: [0][]const u8 = .{};
    var empty_ids: [0]u32 = .{};
    try std.testing.expectEqual(@as(usize, 0), lib.collectUniqueArtists(&empty_names));
    try std.testing.expectEqual(@as(usize, 0), lib.collectMusicTracks(&empty_ids));
}

test "library supports multi-disc (disc_no, track_no) sorting and SDRAM-scale external store" {
    var lib = MusicLibrary.init();
    try lib.addTrack(.{ .id = 10, .title = "D2T2", .artist = "Box", .album = "Anthology", .disc_no = 2, .track_no = 2 });
    try lib.addTrack(.{ .id = 11, .title = "D1T2", .artist = "Box", .album = "Anthology", .disc_no = 1, .track_no = 2 });
    try lib.addTrack(.{ .id = 12, .title = "D2T1", .artist = "Box", .album = "Anthology", .disc_no = 2, .track_no = 1 });
    try lib.addTrack(.{ .id = 13, .title = "D1T1", .artist = "Box", .album = "Anthology", .disc_no = 1, .track_no = 1 });

    var ids: [8]u32 = undefined;
    const n = lib.collectTracksByAlbum("Anthology", &ids);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqualSlices(u32, &.{ 13, 11, 12, 10 }, ids[0..n]);
    try std.testing.expect(lib.albumHasMultipleDiscs("Anthology"));

    const ext = try std.testing.allocator.alloc(TrackMeta, 512);
    defer std.testing.allocator.free(ext);
    lib.attachExternalStore(ext);
    try std.testing.expectEqual(@as(usize, 512), lib.capacity());
    try std.testing.expectEqual(@as(usize, 4), lib.track_count);
    for (0..300) |i| {
        try lib.addTrack(.{ .id = 1000 + @as(u32, @intCast(i)), .title = "T", .artist = "A", .album = "B" });
    }
    try std.testing.expectEqual(@as(usize, 304), lib.track_count);
}
