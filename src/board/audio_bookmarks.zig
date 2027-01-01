//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap binary persistence for audiobook/podcast per-track resume positions,
//! playback speed preferences, and multi-timestamp manual bookmarks stored at
//! `/STATE/BOOKMARKS.BIN` with CRC-32 integrity verification.

const std = @import("std");

pub const bookmarks_file_name: []const u8 = "BOOKMARKS.BIN";
pub const bookmarks_file_path: []const u8 = "/STATE/BOOKMARKS.BIN";
pub const magic: u32 = 0x4B4D_4241; // "ABMK"
pub const version: u16 = 1;

pub const max_resume_entries: usize = 64;
pub const max_manual_bookmarks: usize = 64;
pub const max_label_len: usize = 24;
pub const max_serialized_bytes: usize = 4096;

pub const BookmarkError = error{
    BufferTooSmall,
    CorruptData,
    UnsupportedVersion,
    CrcMismatch,
    TableFull,
    NotFound,
};

pub const ResumeEntry = struct {
    track_id: u32 = 0,
    position_ms: u32 = 0,
    chapter_index: u16 = 0,
    speed_pct: u8 = 100,
};

pub const ManualBookmark = struct {
    track_id: u32 = 0,
    position_ms: u32 = 0,
    chapter_index: u16 = 0,
    label_buf: [max_label_len]u8 = @splat(0),
    label_len: u8 = 0,

    pub fn label(self: *const ManualBookmark) []const u8 {
        return self.label_buf[0..self.label_len];
    }
};

pub const BookmarkStore = struct {
    resumes: [max_resume_entries]ResumeEntry = @splat(.{}),
    resume_count: usize = 0,
    manuals: [max_manual_bookmarks]ManualBookmark = @splat(.{}),
    manual_count: usize = 0,
    dirty: bool = false,

    pub fn clear(self: *BookmarkStore) void {
        self.resume_count = 0;
        self.manual_count = 0;
        self.dirty = false;
    }

    pub fn upsertResume(self: *BookmarkStore, track_id: u32, position_ms: u32, chapter_index: u16, speed_pct: u8) void {
        if (track_id == 0) return;
        const clamped_speed = std.math.clamp(if (speed_pct == 0) @as(u8, 100) else speed_pct, 75, 200);
        for (self.resumes[0..self.resume_count]) |*e| {
            if (e.track_id == track_id) {
                e.position_ms = position_ms;
                e.chapter_index = chapter_index;
                e.speed_pct = clamped_speed;
                self.dirty = true;
                return;
            }
        }
        if (self.resume_count < max_resume_entries) {
            self.resumes[self.resume_count] = .{
                .track_id = track_id,
                .position_ms = position_ms,
                .chapter_index = chapter_index,
                .speed_pct = clamped_speed,
            };
            self.resume_count += 1;
            self.dirty = true;
        } else {
            for (0..max_resume_entries - 1) |i| self.resumes[i] = self.resumes[i + 1];
            self.resumes[max_resume_entries - 1] = .{
                .track_id = track_id,
                .position_ms = position_ms,
                .chapter_index = chapter_index,
                .speed_pct = clamped_speed,
            };
            self.dirty = true;
        }
    }

    pub fn findResume(self: *const BookmarkStore, track_id: u32) ?ResumeEntry {
        for (self.resumes[0..self.resume_count]) |e| {
            if (e.track_id == track_id) return e;
        }
        return null;
    }

    pub fn addManual(self: *BookmarkStore, track_id: u32, position_ms: u32, chapter_index: u16, lbl: []const u8) BookmarkError!void {
        if (track_id == 0) return error.NotFound;
        if (self.manual_count >= max_manual_bookmarks) return error.TableFull;
        var bm = ManualBookmark{
            .track_id = track_id,
            .position_ms = position_ms,
            .chapter_index = chapter_index,
        };
        const n = @min(lbl.len, bm.label_buf.len);
        @memcpy(bm.label_buf[0..n], lbl[0..n]);
        bm.label_len = @intCast(n);
        self.manuals[self.manual_count] = bm;
        self.manual_count += 1;
        self.dirty = true;
    }

    pub fn removeManual(self: *BookmarkStore, track_id: u32, index_in_track: usize) BookmarkError!void {
        var seen: usize = 0;
        for (0..self.manual_count) |i| {
            if (self.manuals[i].track_id != track_id) continue;
            if (seen == index_in_track) {
                var j = i;
                while (j + 1 < self.manual_count) : (j += 1) self.manuals[j] = self.manuals[j + 1];
                self.manual_count -= 1;
                self.dirty = true;
                return;
            }
            seen += 1;
        }
        return error.NotFound;
    }

    pub fn collectManualsForTrack(self: *const BookmarkStore, track_id: u32, out: []ManualBookmark) usize {
        var n: usize = 0;
        for (self.manuals[0..self.manual_count]) |bm| {
            if (bm.track_id == track_id and n < out.len) {
                out[n] = bm;
                n += 1;
            }
        }
        return n;
    }

    pub fn encode(self: *const BookmarkStore, out: []u8) BookmarkError![]const u8 {
        const needed = 12 + self.resume_count * 12 + self.manual_count * 36 + 4;
        if (needed > out.len) return error.BufferTooSmall;
        std.mem.writeInt(u32, out[0..4], magic, .little);
        std.mem.writeInt(u16, out[4..6], version, .little);
        std.mem.writeInt(u16, out[6..8], @intCast(self.resume_count), .little);
        std.mem.writeInt(u16, out[8..10], @intCast(self.manual_count), .little);
        std.mem.writeInt(u16, out[10..12], 0, .little);
        var pos: usize = 12;
        for (self.resumes[0..self.resume_count]) |e| {
            std.mem.writeInt(u32, out[pos..][0..4], e.track_id, .little);
            std.mem.writeInt(u32, out[pos + 4 ..][0..4], e.position_ms, .little);
            std.mem.writeInt(u16, out[pos + 8 ..][0..2], e.chapter_index, .little);
            out[pos + 10] = e.speed_pct;
            out[pos + 11] = 0;
            pos += 12;
        }
        for (self.manuals[0..self.manual_count]) |m| {
            std.mem.writeInt(u32, out[pos..][0..4], m.track_id, .little);
            std.mem.writeInt(u32, out[pos + 4 ..][0..4], m.position_ms, .little);
            std.mem.writeInt(u16, out[pos + 8 ..][0..2], m.chapter_index, .little);
            out[pos + 10] = m.label_len;
            out[pos + 11] = 0;
            @memcpy(out[pos + 12 ..][0..max_label_len], &m.label_buf);
            pos += 36;
        }
        const crc = std.hash.Crc32.hash(out[0..pos]);
        std.mem.writeInt(u32, out[pos..][0..4], crc, .little);
        return out[0 .. pos + 4];
    }

    pub fn decode(self: *BookmarkStore, bytes: []const u8) BookmarkError!void {
        if (bytes.len < 16) return error.CorruptData;
        if (std.mem.readInt(u32, bytes[0..4], .little) != magic) return error.CorruptData;
        if (std.mem.readInt(u16, bytes[4..6], .little) != version) return error.UnsupportedVersion;
        const r_cnt: usize = std.mem.readInt(u16, bytes[6..8], .little);
        const m_cnt: usize = std.mem.readInt(u16, bytes[8..10], .little);
        if (r_cnt > max_resume_entries or m_cnt > max_manual_bookmarks) return error.CorruptData;
        const expected = 12 + r_cnt * 12 + m_cnt * 36 + 4;
        if (bytes.len < expected) return error.CorruptData;
        const stored_crc = std.mem.readInt(u32, bytes[expected - 4 ..][0..4], .little);
        const calc_crc = std.hash.Crc32.hash(bytes[0 .. expected - 4]);
        if (stored_crc != calc_crc) return error.CrcMismatch;

        self.clear();
        var pos: usize = 12;
        for (0..r_cnt) |i| {
            self.resumes[i] = .{
                .track_id = std.mem.readInt(u32, bytes[pos..][0..4], .little),
                .position_ms = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little),
                .chapter_index = std.mem.readInt(u16, bytes[pos + 8 ..][0..2], .little),
                .speed_pct = std.math.clamp(if (bytes[pos + 10] == 0) @as(u8, 100) else bytes[pos + 10], 75, 200),
            };
            pos += 12;
        }
        self.resume_count = r_cnt;
        for (0..m_cnt) |i| {
            var bm = ManualBookmark{
                .track_id = std.mem.readInt(u32, bytes[pos..][0..4], .little),
                .position_ms = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little),
                .chapter_index = std.mem.readInt(u16, bytes[pos + 8 ..][0..2], .little),
                .label_len = @min(bytes[pos + 10], max_label_len),
            };
            @memcpy(&bm.label_buf, bytes[pos + 12 ..][0..max_label_len]);
            self.manuals[i] = bm;
            pos += 36;
        }
        self.manual_count = m_cnt;
        self.dirty = false;
    }
};

test "BookmarkStore round-trips resumes and multi-timestamp bookmarks with CRC32 guard" {
    var st = BookmarkStore{};
    st.upsertResume(42, 5_432_100, 3, 150);
    try st.addManual(42, 1_200_000, 1, "Chapter 2 intro");
    try st.addManual(42, 3_600_000, 2, "Key quote");
    var buf: [max_serialized_bytes]u8 = undefined;
    const raw = try st.encode(&buf);

    var loaded = BookmarkStore{};
    try loaded.decode(raw);
    const res = loaded.findResume(42).?;
    try std.testing.expectEqual(@as(u32, 5_432_100), res.position_ms);
    try std.testing.expectEqual(@as(u8, 150), res.speed_pct);
    var list: [8]ManualBookmark = undefined;
    try std.testing.expectEqual(@as(usize, 2), loaded.collectManualsForTrack(42, &list));
    try std.testing.expectEqualStrings("Key quote", list[1].label());

    buf[16] ^= 0xFF;
    try std.testing.expectError(BookmarkError.CrcMismatch, loaded.decode(raw));
}
