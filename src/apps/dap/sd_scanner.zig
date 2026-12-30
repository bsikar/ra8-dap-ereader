//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Iterative bounded-depth (`<= 8`, zero-heap) recursive music scanner over
//! `/MUSIC`, `/AUDIOBOOKS`, and `/PODCASTS` with SDRAM-backed index support
//! (`>= 16,384` tracks) and `/STATE/MUSICDB.BIN` binary persistence.

const std = @import("std");
const library = @import("library.zig");
const tag_parser = @import("tag_parser.zig");

pub const max_scan_depth: usize = 8;
pub const max_sdram_tracks: usize = 16_384;
pub const musicdb_path: []const u8 = "/STATE/MUSICDB.BIN";
pub const musicdb_magic: u32 = 0x3142_444D; // "MDB1"
pub const musicdb_version: u16 = 1;

pub const default_roots = [_][]const u8{ "/MUSIC", "/AUDIOBOOKS", "/PODCASTS" };

pub const DirEntry = struct {
    name_buf: [64]u8 = @splat(0),
    name_len: u8 = 0,
    is_dir: bool = false,
    file_size: u64 = 0,

    pub fn name(self: *const DirEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn init(n: []const u8, is_dir: bool, file_size: u64) DirEntry {
        var e = DirEntry{ .is_dir = is_dir, .file_size = file_size };
        const cl = @min(n.len, e.name_buf.len);
        @memcpy(e.name_buf[0..cl], n[0..cl]);
        e.name_len = @intCast(cl);
        return e;
    }
};

/// Pluggable zero-heap directory & file-header reader for FAT32 SD or host tests.
pub const ScanBackend = struct {
    ctx: ?*anyopaque = null,
    list_dir_page_fn: *const fn (ctx: ?*anyopaque, dir_path: []const u8, offset: usize, out: []DirEntry) usize,
    read_head_fn: ?*const fn (ctx: ?*anyopaque, full_path: []const u8, dst: []u8) usize = null,
};

pub const ScanStats = struct {
    dirs_visited: u32 = 0,
    files_seen: u32 = 0,
    tracks_added: u32 = 0,
    tracks_updated: u32 = 0,
    depth_clamped: u32 = 0,
    capacity_reached: bool = false,
};

const StackFrame = struct {
    path_buf: [library.max_path_len]u8 = @splat(0),
    path_len: u8 = 0,
    entry_offset: usize = 0,
    is_audiobook_root: bool = false,

    fn path(self: *const StackFrame) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

fn joinPath(parent: []const u8, child: []const u8, out: *[library.max_path_len]u8) ?u8 {
    const need_slash: usize = if (parent.len == 0 or parent[parent.len - 1] == '/') 0 else 1;
    if (parent.len + need_slash + child.len > out.len) return null;
    @memcpy(out[0..parent.len], parent);
    var p = parent.len;
    if (need_slash == 1) {
        out[p] = '/';
        p += 1;
    }
    @memcpy(out[p..][0..child.len], child);
    return @intCast(p + child.len);
}

fn stableTrackId(full_path: []const u8) u32 {
    const h = std.hash.Fnv1a_32.hash(full_path);
    return if (h == 0) 1 else h;
}

/// Iterative bounded-depth (`<= 8`) recursive scanner populating `lib` with parsed tags.
pub fn scanRoots(
    lib: *library.MusicLibrary,
    backend: ScanBackend,
    roots: []const []const u8,
) ScanStats {
    var stats = ScanStats{};
    var stack: [max_scan_depth]StackFrame = @splat(.{});
    var entries: [32]DirEntry = undefined;
    var hdr_buf: [2048]u8 = undefined;

    for (roots) |root_path| {
        if (root_path.len == 0 or root_path.len > library.max_path_len) continue;
        const is_ab = std.ascii.startsWithIgnoreCase(root_path, "/AUDIOBOOKS") or
            std.ascii.startsWithIgnoreCase(root_path, "/PODCASTS");
        var sp: usize = 1;
        stack[0] = .{ .is_audiobook_root = is_ab };
        @memcpy(stack[0].path_buf[0..root_path.len], root_path);
        stack[0].path_len = @intCast(root_path.len);

        while (sp > 0) {
            const top_idx = sp - 1;
            const cur_dir = stack[top_idx].path();
            const cur_off = stack[top_idx].entry_offset;
            const cur_ab = stack[top_idx].is_audiobook_root;
            if (cur_off == 0) stats.dirs_visited +|= 1;

            const n = backend.list_dir_page_fn(backend.ctx, cur_dir, cur_off, &entries);
            if (n == 0) {
                sp -= 1;
                continue;
            }
            stack[top_idx].entry_offset += n;

            var pushed_dir = false;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const e = entries[i];
                const ename = e.name();
                if (ename.len == 0 or std.mem.eql(u8, ename, ".") or std.mem.eql(u8, ename, "..")) continue;
                if (e.is_dir) {
                    if (sp < max_scan_depth) {
                        stack[top_idx].entry_offset = cur_off + i + 1;
                        var next_frame = StackFrame{ .is_audiobook_root = cur_ab };
                        if (joinPath(cur_dir, ename, &next_frame.path_buf)) |plen| {
                            next_frame.path_len = plen;
                            stack[sp] = next_frame;
                            sp += 1;
                            pushed_dir = true;
                            break;
                        }
                    } else {
                        stats.depth_clamped +|= 1;
                    }
                    continue;
                }
                stats.files_seen +|= 1;
                if (tag_parser.codecFromFilename(ename) == null) continue;
                var full_buf: [library.max_path_len]u8 = undefined;
                const full_len = joinPath(cur_dir, ename, &full_buf) orelse continue;
                const full_path = full_buf[0..full_len];
                var hdr_n: usize = 0;
                if (backend.read_head_fn) |rf| {
                    hdr_n = rf(backend.ctx, full_path, &hdr_buf);
                }
                const parsed = tag_parser.parseAudioHeader(ename, cur_dir, hdr_buf[0..hdr_n], e.file_size);
                const tid = stableTrackId(full_path);
                const spec = parsed.toTrackSpec(tid, cur_dir, cur_ab);
                if (lib.findTrackMut(tid)) |existing| {
                    existing.* = library.TrackMeta.init(spec);
                    stats.tracks_updated +|= 1;
                } else {
                    lib.addTrack(spec) catch |err| switch (err) {
                        error.LibraryFull => {
                            stats.capacity_reached = true;
                            return stats;
                        },
                        else => continue,
                    };
                    stats.tracks_added +|= 1;
                }
            }
            if (!pushed_dir and n < entries.len) {
                sp -= 1;
            }
        }
    }
    return stats;
}

/// Binary header for `/STATE/MUSICDB.BIN` SDRAM music index persistence.
pub const MusicDbHeader = extern struct {
    magic: u32 = musicdb_magic,
    version: u16 = musicdb_version,
    record_size: u16 = @sizeOf(library.TrackMeta),
    track_count: u32 = 0,
    crc32: u32 = 0,
};

pub fn serializeMusicDb(lib: *const library.MusicLibrary, out: []u8) error{BufferTooSmall}!usize {
    const hdr_sz = @sizeOf(MusicDbHeader);
    const rec_sz = @sizeOf(library.TrackMeta);
    const tracks = lib.trackSlice();
    const total = hdr_sz + tracks.len * rec_sz;
    if (out.len < total) return error.BufferTooSmall;
    var hasher = std.hash.Crc32.init();
    var p: usize = hdr_sz;
    for (tracks) |*t| {
        const bytes = std.mem.asBytes(t);
        @memcpy(out[p .. p + rec_sz], bytes);
        hasher.update(bytes);
        p += rec_sz;
    }
    const hdr = MusicDbHeader{
        .track_count = @intCast(tracks.len),
        .crc32 = hasher.final(),
    };
    @memcpy(out[0..hdr_sz], std.mem.asBytes(&hdr));
    return total;
}

pub fn deserializeMusicDb(lib: *library.MusicLibrary, data: []const u8) error{ InvalidHeader, ChecksumMismatch }!usize {
    const hdr_sz = @sizeOf(MusicDbHeader);
    if (data.len < hdr_sz) return error.InvalidHeader;
    var hdr: MusicDbHeader = undefined;
    @memcpy(std.mem.asBytes(&hdr), data[0..hdr_sz]);
    if (hdr.magic != musicdb_magic or hdr.version != musicdb_version or hdr.record_size != @sizeOf(library.TrackMeta)) {
        return error.InvalidHeader;
    }
    const rec_sz: usize = hdr.record_size;
    const expected_bytes: usize = hdr_sz + @as(usize, hdr.track_count) * rec_sz;
    if (data.len < expected_bytes) return error.InvalidHeader;
    var hasher = std.hash.Crc32.init();
    hasher.update(data[hdr_sz..expected_bytes]);
    if (hasher.final() != hdr.crc32) return error.ChecksumMismatch;

    lib.clearTracks();
    const cap = lib.capacity();
    const to_load = @min(@as(usize, hdr.track_count), cap);
    var p: usize = hdr_sz;
    for (0..to_load) |_| {
        var meta: library.TrackMeta = undefined;
        @memcpy(std.mem.asBytes(&meta), data[p .. p + rec_sz]);
        lib.appendRawTrack(meta) catch break;
        p += rec_sz;
    }
    return to_load;
}

test "sd_scanner walks nested /MUSIC/Artist/Album/Disc N trees past 32 files and persists MUSICDB.BIN" {
    const MockFs = struct {
        fn listPage(_: ?*anyopaque, dir_path: []const u8, offset: usize, out: []DirEntry) usize {
            if (std.mem.eql(u8, dir_path, "/MUSIC")) {
                const items = [_]DirEntry{DirEntry.init("Miles Davis", true, 0)};
                if (offset >= items.len) return 0;
                out[0] = items[0];
                return 1;
            }
            if (std.mem.eql(u8, dir_path, "/MUSIC/Miles Davis")) {
                const items = [_]DirEntry{DirEntry.init("Bitches Brew", true, 0)};
                if (offset >= items.len) return 0;
                out[0] = items[0];
                return 1;
            }
            if (std.mem.eql(u8, dir_path, "/MUSIC/Miles Davis/Bitches Brew")) {
                const items = [_]DirEntry{
                    DirEntry.init("Disc 2", true, 0),
                    DirEntry.init("Disc 1", true, 0),
                };
                if (offset >= items.len) return 0;
                const n = @min(items.len - offset, out.len);
                for (0..n) |i| out[i] = items[offset + i];
                return n;
            }
            if (std.mem.eql(u8, dir_path, "/MUSIC/Miles Davis/Bitches Brew/Disc 1") or
                std.mem.eql(u8, dir_path, "/MUSIC/Miles Davis/Bitches Brew/Disc 2"))
            {
                const total: usize = 25;
                if (offset >= total) return 0;
                const n = @min(total - offset, out.len);
                for (0..n) |i| {
                    var nbuf: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&nbuf, "{d:0>2} - Track.flac", .{offset + i + 1}) catch unreachable;
                    out[i] = DirEntry.init(s, false, 1024);
                }
                return n;
            }
            return 0;
        }
    };

    var lib = library.MusicLibrary.init();
    const stats = scanRoots(&lib, .{ .list_dir_page_fn = MockFs.listPage }, &.{"/MUSIC"});
    try std.testing.expectEqual(@as(u32, 50), stats.tracks_added);
    try std.testing.expectEqual(@as(usize, 50), lib.track_count);

    var ids: [64]u32 = undefined;
    const n = lib.collectTracksByAlbum("Bitches Brew", &ids);
    try std.testing.expectEqual(@as(usize, 50), n);
    try std.testing.expect(lib.albumHasMultipleDiscs("Bitches Brew"));
    try std.testing.expectEqual(@as(u8, 1), lib.findTrack(ids[0]).?.disc_no);
    try std.testing.expectEqual(@as(u16, 1), lib.findTrack(ids[0]).?.track_no);
    try std.testing.expectEqual(@as(u8, 1), lib.findTrack(ids[24]).?.disc_no);
    try std.testing.expectEqual(@as(u16, 25), lib.findTrack(ids[24]).?.track_no);
    try std.testing.expectEqual(@as(u8, 2), lib.findTrack(ids[25]).?.disc_no);
    try std.testing.expectEqual(@as(u16, 1), lib.findTrack(ids[25]).?.track_no);

    const db_buf = try std.testing.allocator.alloc(u8, @sizeOf(MusicDbHeader) + 50 * @sizeOf(library.TrackMeta));
    defer std.testing.allocator.free(db_buf);
    const written = try serializeMusicDb(&lib, db_buf);
    var lib2 = library.MusicLibrary.init();
    const loaded = try deserializeMusicDb(&lib2, db_buf[0..written]);
    try std.testing.expectEqual(@as(usize, 50), loaded);
    try std.testing.expectEqual(@as(usize, 50), lib2.track_count);
    db_buf[written - 1] ^= 0xFF;
    try std.testing.expectError(error.ChecksumMismatch, deserializeMusicDb(&lib2, db_buf[0..written]));
}
