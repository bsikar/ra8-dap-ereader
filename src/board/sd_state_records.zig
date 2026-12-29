//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! CRC-32 verified fixed-size state persistence records (`/STATE/*.BIN`)
//! for Reader, DAP, and Launcher recent-activity feeds.

const std = @import("std");

pub const max_bookmarks: usize = 16;
pub const max_recent: usize = 8;

pub const StateRecordError = error{
    CorruptState,
    CrcMismatch,
};

pub const ReaderStateRecord = struct {
    pub const magic = [4]u8{ 'R', '8', 'R', 'D' };
    pub const version: u8 = 1;
    pub const wire_size: usize = 120;

    book_id_64: u64 = 0,
    chapter_index: u16 = 0,
    page_index: u16 = 0,
    bookmark_count: u8 = 0,
    bookmarks: [max_bookmarks]u16 = @splat(0),
    active_path_buf: [64]u8 = @splat(0),
    active_path_len: u8 = 0,

    pub fn activePath(self: *const ReaderStateRecord) []const u8 {
        return self.active_path_buf[0..self.active_path_len];
    }

    pub fn setActivePath(self: *ReaderStateRecord, path: []const u8) void {
        const n = @min(path.len, self.active_path_buf.len);
        @memset(&self.active_path_buf, 0);
        @memcpy(self.active_path_buf[0..n], path[0..n]);
        self.active_path_len = @intCast(n);
    }

    pub fn encode(self: *const ReaderStateRecord, out: *[wire_size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..4], &magic);
        out[4] = version;
        out[5] = @min(self.bookmark_count, max_bookmarks);
        out[6] = @min(self.active_path_len, 64);
        std.mem.writeInt(u64, out[8..16], self.book_id_64, .little);
        std.mem.writeInt(u16, out[16..18], self.chapter_index, .little);
        std.mem.writeInt(u16, out[18..20], self.page_index, .little);
        for (self.bookmarks, 0..) |bm, idx| {
            std.mem.writeInt(u16, out[20 + idx * 2 ..][0..2], bm, .little);
        }
        @memcpy(out[52..116], &self.active_path_buf);
        const crc = std.hash.Crc32.hash(out[0..116]);
        std.mem.writeInt(u32, out[116..120], crc, .little);
    }

    pub fn decode(raw: []const u8) StateRecordError!ReaderStateRecord {
        if (raw.len < wire_size) return StateRecordError.CorruptState;
        if (!std.mem.eql(u8, raw[0..4], &magic) or raw[4] != version) return StateRecordError.CorruptState;
        const stored_crc = std.mem.readInt(u32, raw[116..120], .little);
        if (stored_crc != std.hash.Crc32.hash(raw[0..116])) return StateRecordError.CrcMismatch;
        var rec = ReaderStateRecord{
            .book_id_64 = std.mem.readInt(u64, raw[8..16], .little),
            .chapter_index = std.mem.readInt(u16, raw[16..18], .little),
            .page_index = std.mem.readInt(u16, raw[18..20], .little),
            .bookmark_count = @min(raw[5], max_bookmarks),
            .active_path_len = @min(raw[6], 64),
        };
        for (&rec.bookmarks, 0..) |*bm, idx| {
            bm.* = std.mem.readInt(u16, raw[20 + idx * 2 ..][0..2], .little);
        }
        @memcpy(&rec.active_path_buf, raw[52..116]);
        return rec;
    }
};

pub const DapStateRecord = struct {
    pub const magic = [4]u8{ 'R', '8', 'D', 'P' };
    pub const version: u8 = 1;
    pub const wire_size: usize = 32;

    volume_half_db: i16 = -60,
    route: u8 = 0,
    amp_mode: u8 = 0,
    eq_preset: u8 = 0,
    dac_filter: u8 = 0,
    last_track_id: u32 = 0,
    resume_pos_ms: u32 = 0,

    pub fn encode(self: *const DapStateRecord, out: *[wire_size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..4], &magic);
        out[4] = version;
        out[5] = self.route;
        out[6] = self.amp_mode;
        out[7] = self.eq_preset;
        out[8] = self.dac_filter;
        std.mem.writeInt(i16, out[10..12], self.volume_half_db, .little);
        std.mem.writeInt(u32, out[12..16], self.last_track_id, .little);
        std.mem.writeInt(u32, out[16..20], self.resume_pos_ms, .little);
        const crc = std.hash.Crc32.hash(out[0..28]);
        std.mem.writeInt(u32, out[28..32], crc, .little);
    }

    pub fn decode(raw: []const u8) StateRecordError!DapStateRecord {
        if (raw.len < wire_size) return StateRecordError.CorruptState;
        if (!std.mem.eql(u8, raw[0..4], &magic) or raw[4] != version) return StateRecordError.CorruptState;
        const stored_crc = std.mem.readInt(u32, raw[28..32], .little);
        if (stored_crc != std.hash.Crc32.hash(raw[0..28])) return StateRecordError.CrcMismatch;
        return .{
            .route = raw[5],
            .amp_mode = raw[6],
            .eq_preset = raw[7],
            .dac_filter = raw[8],
            .volume_half_db = std.mem.readInt(i16, raw[10..12], .little),
            .last_track_id = std.mem.readInt(u32, raw[12..16], .little),
            .resume_pos_ms = std.mem.readInt(u32, raw[16..20], .little),
        };
    }
};

pub const RecentEntryWire = struct {
    kind: u8 = 0,
    app_id_buf: [16]u8 = @splat(0),
    app_id_len: u8 = 0,
    label_buf: [32]u8 = @splat(0),
    label_len: u8 = 0,
    timestamp_s: u64 = 0,

    pub fn appId(self: *const RecentEntryWire) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }

    pub fn label(self: *const RecentEntryWire) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn init(kind: u8, app_id: []const u8, lbl: []const u8, ts_s: u64) RecentEntryWire {
        var e = RecentEntryWire{ .kind = kind, .timestamp_s = ts_s };
        const an = @min(app_id.len, e.app_id_buf.len);
        const ln = @min(lbl.len, e.label_buf.len);
        @memcpy(e.app_id_buf[0..an], app_id[0..an]);
        @memcpy(e.label_buf[0..ln], lbl[0..ln]);
        e.app_id_len = @intCast(an);
        e.label_len = @intCast(ln);
        return e;
    }
};

pub const RecentStateRecord = struct {
    pub const magic = [4]u8{ 'R', '8', 'R', 'C' };
    pub const version: u8 = 1;
    pub const entry_wire_size: usize = 60;
    pub const wire_size: usize = 8 + max_recent * entry_wire_size + 4; // 492 bytes (fits in 1 sector!)

    count: u8 = 0,
    entries: [max_recent]RecentEntryWire = @splat(.{}),

    pub fn encode(self: *const RecentStateRecord, out: *[wire_size]u8) void {
        @memset(out, 0);
        @memcpy(out[0..4], &magic);
        out[4] = version;
        out[5] = @min(self.count, max_recent);
        for (self.entries, 0..) |e, idx| {
            const off = 8 + idx * entry_wire_size;
            out[off] = e.kind;
            out[off + 1] = @min(e.app_id_len, 16);
            out[off + 2] = @min(e.label_len, 32);
            @memcpy(out[off + 4 .. off + 20], &e.app_id_buf);
            @memcpy(out[off + 20 .. off + 52], &e.label_buf);
            std.mem.writeInt(u64, out[off + 52 ..][0..8], e.timestamp_s, .little);
        }
        const crc = std.hash.Crc32.hash(out[0 .. wire_size - 4]);
        std.mem.writeInt(u32, out[wire_size - 4 ..][0..4], crc, .little);
    }

    pub fn decode(raw: []const u8) StateRecordError!RecentStateRecord {
        if (raw.len < wire_size) return StateRecordError.CorruptState;
        if (!std.mem.eql(u8, raw[0..4], &magic) or raw[4] != version) return StateRecordError.CorruptState;
        const stored_crc = std.mem.readInt(u32, raw[wire_size - 4 ..][0..4], .little);
        if (stored_crc != std.hash.Crc32.hash(raw[0 .. wire_size - 4])) return StateRecordError.CrcMismatch;
        var rec = RecentStateRecord{ .count = @min(raw[5], max_recent) };
        for (&rec.entries, 0..) |*e, idx| {
            const off = 8 + idx * entry_wire_size;
            e.kind = raw[off];
            e.app_id_len = @min(raw[off + 1], 16);
            e.label_len = @min(raw[off + 2], 32);
            @memcpy(&e.app_id_buf, raw[off + 4 .. off + 20]);
            @memcpy(&e.label_buf, raw[off + 20 .. off + 52]);
            e.timestamp_s = std.mem.readInt(u64, raw[off + 52 ..][0..8], .little);
        }
        return rec;
    }
};

test "Reader, DAP, and Recent state records round-trip and reject corruption" {
    var r = ReaderStateRecord{
        .book_id_64 = 0x1122_3344_5566_7788,
        .chapter_index = 4,
        .page_index = 19,
        .bookmark_count = 2,
    };
    r.bookmarks[0] = 7;
    r.bookmarks[1] = 19;
    r.setActivePath("/BOOKS/ALICE.EPUB");
    var r_wire: [ReaderStateRecord.wire_size]u8 = undefined;
    r.encode(&r_wire);
    const r_dec = try ReaderStateRecord.decode(&r_wire);
    try std.testing.expectEqual(r.book_id_64, r_dec.book_id_64);
    try std.testing.expectEqual(@as(u16, 19), r_dec.page_index);
    try std.testing.expectEqualStrings("/BOOKS/ALICE.EPUB", r_dec.activePath());
    try std.testing.expectError(StateRecordError.CorruptState, ReaderStateRecord.decode(r_wire[0..10]));
    r_wire[12] ^= 0x01;
    try std.testing.expectError(StateRecordError.CrcMismatch, ReaderStateRecord.decode(&r_wire));

    const d = DapStateRecord{
        .volume_half_db = -36,
        .route = 2,
        .amp_mode = 1,
        .eq_preset = 3,
        .dac_filter = 5,
        .last_track_id = 42,
        .resume_pos_ms = 98_765,
    };
    var d_wire: [DapStateRecord.wire_size]u8 = undefined;
    d.encode(&d_wire);
    const d_dec = try DapStateRecord.decode(&d_wire);
    try std.testing.expectEqual(d.volume_half_db, d_dec.volume_half_db);
    try std.testing.expectEqual(d.resume_pos_ms, d_dec.resume_pos_ms);
    d_wire[15] ^= 0x80;
    try std.testing.expectError(StateRecordError.CrcMismatch, DapStateRecord.decode(&d_wire));

    var rec = RecentStateRecord{ .count = 2 };
    rec.entries[0] = RecentEntryWire.init(1, "reader", "Frankenstein", 1234);
    rec.entries[1] = RecentEntryWire.init(3, "camera", "IMG_0001.PGM", 5678);
    var rec_wire: [RecentStateRecord.wire_size]u8 = undefined;
    rec.encode(&rec_wire);
    const rec_dec = try RecentStateRecord.decode(&rec_wire);
    try std.testing.expectEqual(@as(u8, 2), rec_dec.count);
    try std.testing.expectEqualStrings("reader", rec_dec.entries[0].appId());
    try std.testing.expectEqualStrings("IMG_0001.PGM", rec_dec.entries[1].label());
    rec_wire[100] ^= 0xFF;
    try std.testing.expectError(StateRecordError.CrcMismatch, RecentStateRecord.decode(&rec_wire));
}
