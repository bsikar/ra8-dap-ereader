//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap M3U / M3U8 playlist parser and serializer for
//! `bsikar/ra8-dap-ereader` (`/MUSIC/*.M3U`, `/MUSIC/*.M3U8`, `/STATE/FAVS.M3U`).

const std = @import("std");

pub const max_entries: usize = 64;
pub const max_path_len: usize = 96;
pub const max_title_len: usize = 64;

pub const M3uEntry = struct {
    path_buf: [max_path_len]u8 = @splat(0),
    path_len: u8 = 0,
    title_buf: [max_title_len]u8 = @splat(0),
    title_len: u8 = 0,
    duration_s: i32 = -1,

    pub fn path(self: *const M3uEntry) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn title(self: *const M3uEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }
};

pub const M3uPlaylist = struct {
    entries: [max_entries]M3uEntry = @splat(.{}),
    count: usize = 0,
    is_extended: bool = false,

    pub fn slice(self: *const M3uPlaylist) []const M3uEntry {
        return self.entries[0..self.count];
    }
};

fn trimLine(raw: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = raw.len;
    while (a < b and (raw[a] == ' ' or raw[a] == '\t' or raw[a] == '\r')) a += 1;
    while (b > a and (raw[b - 1] == ' ' or raw[b - 1] == '\t' or raw[b - 1] == '\r')) b -= 1;
    return raw[a..b];
}

pub fn resolveEntryPath(base_dir: []const u8, raw_path: []const u8, out: []u8) ?[]const u8 {
    if (raw_path.len == 0 or out.len == 0) return null;
    var tmp: [192]u8 = undefined;
    var tlen: usize = 0;
    const is_abs = raw_path[0] == '/' or raw_path[0] == '\\';
    if (!is_abs and base_dir.len > 0) {
        for (base_dir) |c| {
            if (tlen >= tmp.len) return null;
            tmp[tlen] = if (c == '\\') '/' else c;
            tlen += 1;
        }
        if (tlen > 0 and tmp[tlen - 1] != '/') {
            if (tlen >= tmp.len) return null;
            tmp[tlen] = '/';
            tlen += 1;
        }
    }
    for (raw_path) |c| {
        if (tlen >= tmp.len) return null;
        tmp[tlen] = if (c == '\\') '/' else c;
        tlen += 1;
    }

    var segs: [16][]const u8 = undefined;
    var seg_n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, tmp[0..tlen], '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (seg_n > 0) seg_n -= 1;
            continue;
        }
        if (seg_n < segs.len) {
            segs[seg_n] = seg;
            seg_n += 1;
        }
    }
    if (seg_n == 0) return null;
    var pos: usize = 0;
    for (segs[0..seg_n]) |seg| {
        if (pos + 1 + seg.len > out.len) return null;
        out[pos] = '/';
        pos += 1;
        @memcpy(out[pos..][0..seg.len], seg);
        pos += seg.len;
    }
    return out[0..pos];
}

pub fn parseM3u(bytes: []const u8, base_dir: []const u8, out: *M3uPlaylist) usize {
    out.* = .{};
    var data = bytes;
    if (data.len >= 3 and data[0] == 0xEF and data[1] == 0xBB and data[2] == 0xBF) {
        data = data[3..];
    }

    var pending_dur: i32 = -1;
    var pending_title: []const u8 = "";

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw_line| {
        const line = trimLine(raw_line);
        if (line.len == 0) continue;
        if (line[0] == '#') {
            if (std.ascii.startsWithIgnoreCase(line, "#EXTM3U")) {
                out.is_extended = true;
            } else if (std.ascii.startsWithIgnoreCase(line, "#EXTINF:")) {
                const rest = line[8..];
                if (std.mem.indexOfScalar(u8, rest, ',')) |comma| {
                    pending_dur = std.fmt.parseInt(i32, trimLine(rest[0..comma]), 10) catch -1;
                    pending_title = trimLine(rest[comma + 1 ..]);
                } else {
                    pending_dur = std.fmt.parseInt(i32, trimLine(rest), 10) catch -1;
                    pending_title = "";
                }
            }
            continue;
        }
        if (out.count >= max_entries) break;
        var entry = M3uEntry{ .duration_s = pending_dur };
        if (resolveEntryPath(base_dir, line, &entry.path_buf)) |norm| {
            entry.path_len = @intCast(norm.len);
            if (pending_title.len > 0) {
                const tl = @min(pending_title.len, entry.title_buf.len);
                @memcpy(entry.title_buf[0..tl], pending_title[0..tl]);
                entry.title_len = @intCast(tl);
            }
            out.entries[out.count] = entry;
            out.count += 1;
        }
        pending_dur = -1;
        pending_title = "";
    }
    return out.count;
}

pub const FormatItem = struct {
    path: []const u8,
    title: []const u8 = "",
    duration_s: i32 = -1,
};

pub fn formatM3u(items: []const FormatItem, out: []u8) error{BufferTooSmall}![]const u8 {
    var pos: usize = 0;
    const hdr = "#EXTM3U\n";
    if (hdr.len > out.len) return error.BufferTooSmall;
    @memcpy(out[0..hdr.len], hdr);
    pos = hdr.len;
    for (items) |it| {
        if (it.path.len == 0) continue;
        if (it.title.len > 0 or it.duration_s >= 0) {
            const line = std.fmt.bufPrint(out[pos..], "#EXTINF:{d},{s}\n", .{ it.duration_s, it.title }) catch
                return error.BufferTooSmall;
            pos += line.len;
        }
        if (pos + it.path.len + 1 > out.len) return error.BufferTooSmall;
        @memcpy(out[pos..][0..it.path.len], it.path);
        pos += it.path.len;
        out[pos] = '\n';
        pos += 1;
    }
    return out[0..pos];
}

test "M3U/M3U8 parser handles UTF-8 BOM, EXTINF, Windows slashes, and relative paths" {
    const sample = "\xEF\xBB\xBF#EXTM3U\r\n" ++
        "#EXTINF:245,Miles Davis - So What\r\n" ++
        "Jazz\\01_So_What.flac\r\n" ++
        "# comment line\n" ++
        "../AUDIOBOOKS/Chapter1.m4b\n" ++
        "/MUSIC/Bonus/02.opus\n";
    var pl: M3uPlaylist = .{};
    const n = parseM3u(sample, "/MUSIC", &pl);
    try std.testing.expect(pl.is_extended);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("/MUSIC/Jazz/01_So_What.flac", pl.entries[0].path());
    try std.testing.expectEqualStrings("Miles Davis - So What", pl.entries[0].title());
    try std.testing.expectEqual(@as(i32, 245), pl.entries[0].duration_s);
    try std.testing.expectEqualStrings("/AUDIOBOOKS/Chapter1.m4b", pl.entries[1].path());
    try std.testing.expectEqualStrings("/MUSIC/Bonus/02.opus", pl.entries[2].path());

    var enc_buf: [512]u8 = undefined;
    const enc = try formatM3u(&.{
        .{ .path = "/MUSIC/01.flac", .title = "Track One", .duration_s = 180 },
        .{ .path = "/MUSIC/02.opus" },
    }, &enc_buf);
    var pl2: M3uPlaylist = .{};
    try std.testing.expectEqual(@as(usize, 2), parseM3u(enc, "/MUSIC", &pl2));
    try std.testing.expectEqualStrings("/MUSIC/01.flac", pl2.entries[0].path());
    try std.testing.expectEqualStrings("Track One", pl2.entries[0].title());
    try std.testing.expectEqualStrings("/MUSIC/02.opus", pl2.entries[1].path());
}
