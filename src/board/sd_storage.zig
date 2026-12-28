//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding microSD FAT32 storage & persistence service for
//! `bsikar/ra8-dap-ereader`.
//!
//! Composes `fw_drv_comms` FAT32/SDHI with random-access reads, atomic writes, and state persistence.

const std = @import("std");
pub const wav_parser = @import("wav_parser.zig");
pub const sd_stream_io = @import("sd_stream_io.zig");
pub const SECTOR_SIZE: usize = 512;
pub const max_name_len: usize = 128;
pub const max_dir_list: usize = 32;
pub const max_bookmarks: usize = 16;
pub const max_recent: usize = 8;
pub const dir_books = "/BOOKS";
pub const dir_music = "/MUSIC";
pub const dir_camera = "/DCIM/RA8CAM";
pub const dir_fwapps = "/FWAPPS";
pub const dir_state = "/STATE";
pub const file_reader_state = "READER.BIN";
pub const file_dap_state = "DAP.BIN";
pub const file_recent_state = "RECENT.BIN";
const fsinfo_lead_sig: u32 = 0x4161_5252;
const fsinfo_struct_sig: u32 = 0x6141_7272;
const fsinfo_trail_sig: u32 = 0xAA55_0000;
const fsinfo_off_struct: usize = 484;
const fsinfo_off_free: usize = 488;
const fsinfo_off_next: usize = 492;
const fsinfo_off_trail: usize = 508;
const fsinfo_unknown: u32 = 0xFFFF_FFFF;
pub const StorageError = error{
    CardNotPresent,
    NotMounted,
    HotEjectLatched,
    WriteProtected,
    IoFailed,
    InvalidFilesystem,
    InvalidPath,
    InvalidFileName,
    NotFound,
    NotADirectory,
    IsADirectory,
    DiskFull,
    DirectoryFull,
    BufferTooSmall,
    CorruptState,
    CrcMismatch,
    BadCluster,
};
pub const CardEvent = enum(u8) {
    unchanged,
    mounted,
    mount_failed,
    hot_ejected,
};
pub const StorageStats = struct {
    sd_present: bool = false,
    sd_mounted: bool = false,
    stats_valid: bool = false,
    sd_total_mib: u32 = 0,
    sd_free_mib: u32 = 0,
    sd_free_kb: u32 = 0,
    sd_books_mib: u32 = 0,
    sd_audio_mib: u32 = 0,
    sd_photos_mib: u32 = 0,
    sd_apps_mib: u32 = 0,
    sd_other_mib: u32 = 0,
    total_clusters: u32 = 0,
    free_clusters: u32 = 0,
    sectors_per_cluster: u8 = 0,
};
pub const MediaEntry = struct {
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    is_dir: bool = false,
    file_size: u32 = 0,
    pub fn name(self: *const MediaEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};
pub const PgmHeader = struct {
    width: u16,
    height: u16,
    max_val: u8,
    data_offset: usize,
};
/// Format an ASCII P5 binary grayscale PGM header (`"P5\n<w> <h>\n255\n"`).
pub fn formatPgmHeader(buf: []u8, width: u16, height: u16) StorageError![]const u8 {
    if (width == 0 or height == 0) return StorageError.InvalidPath;
    return std.fmt.bufPrint(buf, "P5\n{d} {d}\n255\n", .{ width, height }) catch
        return StorageError.BufferTooSmall;
}
/// Parse a binary P5 PGM header and return dimensions + pixel byte offset.
pub fn parsePgmHeader(data: []const u8) ?PgmHeader {
    if (data.len < 9 or data[0] != 'P' or data[1] != '5') return null;
    var i: usize = 2;
    const w = parsePgmUint(data, &i) orelse return null;
    const h = parsePgmUint(data, &i) orelse return null;
    const maxv = parsePgmUint(data, &i) orelse return null;
    if (w == 0 or w > 16384 or h == 0 or h > 16384 or maxv == 0 or maxv > 255) return null;
    if (i >= data.len or !isPgmSpace(data[i])) return null;
    i += 1;
    const expected: usize = @as(usize, @intCast(w)) * @as(usize, @intCast(h));
    if (data.len - i < expected) return null;
    return .{ .width = @intCast(w), .height = @intCast(h), .max_val = @intCast(maxv), .data_offset = i };
}
fn isPgmSpace(ch: u8) bool {
    return ch == ' ' or ch == '\n' or ch == '\r' or ch == '\t';
}
fn parsePgmUint(data: []const u8, idx: *usize) ?u32 {
    while (idx.* < data.len) {
        if (isPgmSpace(data[idx.*])) {
            idx.* += 1;
        } else if (data[idx.*] == '#') {
            while (idx.* < data.len and data[idx.*] != '\n') : (idx.* += 1) {}
        } else {
            break;
        }
    }
    const start = idx.*;
    var val: u32 = 0;
    while (idx.* < data.len and data[idx.*] >= '0' and data[idx.*] <= '9') : (idx.* += 1) {
        val = std.math.mul(u32, val, 10) catch return null;
        val = std.math.add(u32, val, data[idx.*] - '0') catch return null;
    }
    if (idx.* == start) return null;
    return val;
}
fn normalizeCameraNameExt(req_path: []const u8, ext4: *const [4]u8, out: *[12]u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, req_path, '/')) |s| req_path[s + 1 ..] else req_path;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len;
    var stem_len: usize = 0;
    for (base[0..dot]) |ch| {
        if (stem_len >= 8) break;
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') {
            out[stem_len] = std.ascii.toUpper(ch);
            stem_len += 1;
        }
    }
    if (stem_len == 0) {
        @memcpy(out[0..7], "IMG0001");
        stem_len = 7;
    }
    @memcpy(out[stem_len .. stem_len + 4], ext4);
    return out[0 .. stem_len + 4];
}
/// Uppercase 8.3 `.JPG` (default) or legacy `.PGM` filename from a camera path.
pub fn normalizeCameraPhotoName(req_path: []const u8, out: *[12]u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, req_path, '/')) |s| req_path[s + 1 ..] else req_path;
    return normalizeCameraNameExt(req_path, if (hasAnyExtIgnoreCase(base, &.{".PGM"})) ".PGM" else ".JPG", out);
}
pub fn normalizeCameraPgmName(req_path: []const u8, out: *[12]u8) []const u8 {
    return normalizeCameraNameExt(req_path, ".PGM", out);
}
// ---------------------------------------------------------------------------
// CRC-32 verified fixed-size state persistence records (/STATE/*.BIN)
// ---------------------------------------------------------------------------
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
    pub fn decode(raw: []const u8) StorageError!ReaderStateRecord {
        if (raw.len < wire_size) return StorageError.CorruptState;
        if (!std.mem.eql(u8, raw[0..4], &magic) or raw[4] != version) return StorageError.CorruptState;
        const stored_crc = std.mem.readInt(u32, raw[116..120], .little);
        if (stored_crc != std.hash.Crc32.hash(raw[0..116])) return StorageError.CrcMismatch;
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
    pub fn decode(raw: []const u8) StorageError!DapStateRecord {
        if (raw.len < wire_size) return StorageError.CorruptState;
        if (!std.mem.eql(u8, raw[0..4], &magic) or raw[4] != version) return StorageError.CorruptState;
        const stored_crc = std.mem.readInt(u32, raw[28..32], .little);
        if (stored_crc != std.hash.Crc32.hash(raw[0..28])) return StorageError.CrcMismatch;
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
    pub fn decode(raw: []const u8) StorageError!RecentStateRecord {
        if (raw.len < wire_size) return StorageError.CorruptState;
        if (!std.mem.eql(u8, raw[0..4], &magic) or raw[4] != version) return StorageError.CorruptState;
        const stored_crc = std.mem.readInt(u32, raw[wire_size - 4 ..][0..4], .little);
        if (stored_crc != std.hash.Crc32.hash(raw[0 .. wire_size - 4])) return StorageError.CrcMismatch;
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
/// Optional camera pixel-frame provider callback for `makeCameraCaptureSink`.
pub const CameraFrameProvider = struct {
    ptr: *anyopaque,
    getFrame: *const fn (ptr: *anyopaque) ?struct { width: u16, height: u16, pixels: []const u8 },
};
/// Zero-heap FAT32 + SDHI storage service parameterized over `fw_drv_comms`.
pub fn SdStorageService(comptime Comms: type) type {
    return struct {
        const Self = @This();
        const BlkDev = Comms.SdhiBlockDevice(4);
        const FatVol = Comms.Fat32Volume;
        const AtomicWriter = Comms.AtomicFileWriter;
        const BlockIo = Comms.BlockIo;
        const BusError = Comms.BusError;
        raw_io: BlockIo,
        blk: BlkDev,
        vol: FatVol = undefined,
        mounted: bool = false,
        user_ejected: bool = false,
        last_card_present: bool = false,
        cached_free_clusters: u32 = 0,
        temp_seq: u16 = 1,
        range_cache: sd_stream_io.RangeReadCache = .{},
        stats: StorageStats = .{},
        pub fn init(raw_io: BlockIo) Self {
            return .{ .raw_io = raw_io, .blk = BlkDev.init(raw_io) };
        }
        fn cachedBlockIo(self: *Self) BlockIo {
            const Shim = struct {
                fn asSelf(raw: *anyopaque) *Self {
                    return @ptrCast(@alignCast(raw));
                }
                fn mapSdErr(err: Comms.SdError) BusError {
                    return switch (err) {
                        error.CardNotPresent, error.HotEjectLatched => BusError.MediaRemoved,
                        error.NotInitialized => BusError.NotReady,
                        error.WriteProtected => BusError.WriteProtected,
                        error.OutOfRange => BusError.OutOfRange,
                        error.InvalidCsd, error.IoFailed => BusError.IoError,
                    };
                }
                fn isIns(raw: *anyopaque) bool {
                    const s = asSelf(raw);
                    return s.raw_io.isCardInserted(s.raw_io.ptr);
                }
                fn isWp(raw: *anyopaque) bool {
                    const s = asSelf(raw);
                    return s.raw_io.isWriteProtected(s.raw_io.ptr);
                }
                fn cidCsd(raw: *anyopaque, cid: *[16]u8, csd: *[16]u8) BusError!void {
                    const s = asSelf(raw);
                    return s.raw_io.readCidCsd(s.raw_io.ptr, cid, csd);
                }
                fn rSec(raw: *anyopaque, lba: u32, out: *[SECTOR_SIZE]u8) BusError!void {
                    asSelf(raw).blk.readSector(lba, out) catch |err| return mapSdErr(err);
                }
                fn wSec(raw: *anyopaque, lba: u32, data: *const [SECTOR_SIZE]u8) BusError!void {
                    asSelf(raw).blk.writeSector(lba, data) catch |err| return mapSdErr(err);
                }
                fn syncHw(raw: *anyopaque) BusError!void {
                    _ = asSelf(raw).blk.flushAll() catch |err| return mapSdErr(err);
                }
            };
            return .{ .ptr = @ptrCast(self), .isCardInserted = Shim.isIns, .isWriteProtected = Shim.isWp, .readCidCsd = Shim.cidCsd, .readSector = Shim.rSec, .writeSector = Shim.wSec, .syncHardware = Shim.syncHw };
        }
        fn volume(self: *Self) StorageError!*FatVol {
            if (!self.mounted) return StorageError.NotMounted;
            self.vol.io = self.cachedBlockIo();
            return &self.vol;
        }
        pub fn isCardPresent(self: *const Self) bool {
            return self.raw_io.isCardInserted(self.raw_io.ptr);
        }
        pub fn isMounted(self: *const Self) bool {
            return self.mounted and self.isCardPresent();
        }
        pub fn mount(self: *Self, opts: Comms.MountOptions) StorageError!void {
            self.mounted = false;
            self.range_cache.invalidate();
            self.stats = .{};
            self.last_card_present = self.isCardPresent();
            if (!self.last_card_present) return StorageError.CardNotPresent;
            self.blk.mount() catch |err| return mapSdToStorage(err);
            self.vol = FatVol.mount(self.cachedBlockIo(), opts) catch |err| return mapFatToStorage(err);
            self.mounted = true;
            self.user_ejected = false;
            if (!self.raw_io.isWriteProtected(self.raw_io.ptr)) {
                _ = Comms.fat32_atomic.cleanupOrphanTemps(self.volume() catch return, dir_state) catch {};
                _ = Comms.fat32_atomic.cleanupOrphanTemps(self.volume() catch return, dir_camera) catch {};
            }
            self.cached_free_clusters = try self.queryFreeClusters();
            _ = self.refreshStats();
        }
        pub fn safeEject(self: *Self) void {
            if (self.mounted) _ = self.blk.flushAll() catch {};
            self.mounted = false;
            self.user_ejected = true;
            self.range_cache.invalidate();
            self.cached_free_clusters = 0;
            self.stats = .{ .sd_present = self.isCardPresent() };
        }
        pub fn pollCardDetect(self: *Self, opts: Comms.MountOptions) CardEvent {
            const present = self.isCardPresent();
            defer self.last_card_present = present;
            if (!present) {
                self.user_ejected = false;
                const was = self.mounted;
                self.mounted = false;
                self.cached_free_clusters = 0;
                self.stats = .{};
                return if (was) .hot_ejected else .unchanged;
            }
            if (!self.mounted and !self.user_ejected) {
                self.mount(opts) catch {
                    self.stats = .{ .sd_present = true };
                    return .mount_failed;
                };
                return .mounted;
            }
            return .unchanged;
        }
        pub fn queryFreeClusters(self: *Self) StorageError!u32 {
            const v = try self.volume();
            return (try readFsInfoFreeClusters(v)) orelse scanFreeClustersBatched(v);
        }
        pub fn refreshStats(self: *Self) StorageStats {
            const present = self.isCardPresent();
            if (!present or !self.mounted) {
                self.stats = .{ .sd_present = present };
                return self.stats;
            }
            const v = self.volume() catch {
                self.stats = .{ .sd_present = present };
                return self.stats;
            };
            const clus_bytes: u64 = @as(u64, v.bpb.sectors_per_cluster) * SECTOR_SIZE;
            const total_bytes: u64 = @as(u64, v.bpb.total_clusters) * clus_bytes;
            const free_clus = @min(self.cached_free_clusters, v.bpb.total_clusters);
            const free_bytes: u64 = @as(u64, free_clus) * clus_bytes;
            const total_mib: u32 = @intCast(@min(total_bytes / (1024 * 1024), std.math.maxInt(u32)));
            const free_mib: u32 = @intCast(@min(free_bytes / (1024 * 1024), total_mib));
            const free_kb: u32 = @intCast(@min(free_bytes / 1024, std.math.maxInt(u32)));
            const books_mib = bytesToMibCeil(self.tallyDirBytes(dir_books));
            const audio_mib = bytesToMibCeil(self.tallyDirBytes(dir_music));
            const photos_mib = bytesToMibCeil(self.tallyDirBytes(dir_camera));
            const apps_mib = bytesToMibCeil(self.tallyDirBytes(dir_fwapps));
            const other_mib = (total_mib -| free_mib) -| (books_mib +| audio_mib +| photos_mib +| apps_mib);
            self.stats = .{
                .sd_present = true,
                .sd_mounted = true,
                .stats_valid = true,
                .sd_total_mib = total_mib,
                .sd_free_mib = free_mib,
                .sd_free_kb = free_kb,
                .sd_books_mib = books_mib,
                .sd_audio_mib = audio_mib,
                .sd_photos_mib = photos_mib,
                .sd_apps_mib = apps_mib,
                .sd_other_mib = other_mib,
                .total_clusters = v.bpb.total_clusters,
                .free_clusters = free_clus,
                .sectors_per_cluster = v.bpb.sectors_per_cluster,
            };
            return self.stats;
        }
        fn tallyDirBytes(self: *Self, dir_path: []const u8) u64 {
            const v = self.volume() catch return 0;
            const ent = v.statPath(dir_path) catch return 0;
            if (!ent.is_dir) return 0;
            var list_buf: [max_dir_list]Comms.DirEntry = undefined;
            const items = v.listDir(ent.first_cluster, &list_buf) catch return 0;
            var total: u64 = 0;
            for (items) |it| {
                if (!it.is_dir) total +|= it.file_size;
            }
            return total;
        }
        pub fn ensureDir(self: *Self, abs_path: []const u8) StorageError!u32 {
            const v = try self.volume();
            if (abs_path.len == 0 or abs_path[0] != '/') return StorageError.InvalidPath;
            if (v.io.isWriteProtected(v.io.ptr)) return StorageError.WriteProtected;
            var parent_clus = v.bpb.root_cluster;
            var it = std.mem.splitScalar(u8, abs_path[1..], '/');
            var list_buf: [max_dir_list]Comms.DirEntry = undefined;
            var created_any = false;
            while (it.next()) |seg| {
                if (seg.len == 0) continue;
                if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return StorageError.InvalidPath;
                const entries = v.listDir(parent_clus, &list_buf) catch |err| return mapFatToStorage(err);
                var existing: ?Comms.DirEntry = null;
                for (entries) |e| {
                    if (std.ascii.eqlIgnoreCase(e.name(), seg)) {
                        existing = e;
                        break;
                    }
                }
                if (existing) |e| {
                    if (!e.is_dir) return StorageError.NotADirectory;
                    parent_clus = e.first_cluster;
                    continue;
                }
                var short_name: [11]u8 = undefined;
                Comms.fat32_atomic.encodeShortName83(seg, &short_name) catch
                    return StorageError.InvalidFileName;
                const new_clus = try createSubdir(v, parent_clus, &short_name);
                self.cached_free_clusters -|= 1;
                parent_clus = new_clus;
                created_any = true;
            }
            if (created_any) {
                try writeFsInfoFreeClusters(v, self.cached_free_clusters);
                _ = self.blk.flushAll() catch |err| return mapSdToStorage(err);
            }
            return parent_clus;
        }
        fn joinPath(dir_path: []const u8, name: []const u8, out: []u8) ?[]const u8 {
            const need_slash = dir_path.len == 0 or dir_path[dir_path.len - 1] != '/';
            const total = dir_path.len + @as(usize, @intFromBool(need_slash)) + name.len;
            if (total > out.len) return null;
            @memcpy(out[0..dir_path.len], dir_path);
            var pos = dir_path.len;
            if (need_slash) {
                out[pos] = '/';
                pos += 1;
            }
            @memcpy(out[pos .. pos + name.len], name);
            return out[0..total];
        }
        fn writeAtomicChunks(
            self: *Self,
            dir_path: []const u8,
            file_name_83: []const u8,
            chunks: []const []const u8,
        ) StorageError!Comms.CommitReceipt {
            _ = try self.ensureDir(dir_path);
            const v = try self.volume();
            const clus_bytes: u32 = @as(u32, v.bpb.sectors_per_cluster) * @as(u32, SECTOR_SIZE);
            var full_path_buf: [128]u8 = undefined;
            const prev_clus: u32 = blk: {
                const full_p = joinPath(dir_path, file_name_83, &full_path_buf) orelse break :blk 0;
                const old_ent = v.statPath(full_p) catch break :blk 0;
                if (old_ent.is_dir or old_ent.file_size == 0) break :blk 0;
                break :blk @intCast((old_ent.file_size + clus_bytes - 1) / clus_bytes);
            };
            const pre_free = self.cached_free_clusters;
            const seq = self.temp_seq;
            self.temp_seq +%= 1;
            var writer = AtomicWriter.begin(v, dir_path, file_name_83, seq) catch |err|
                return mapAtomicToStorage(err);
            errdefer writer.abort();
            for (chunks) |chunk| {
                writer.write(chunk) catch |err| return mapAtomicToStorage(err);
            }
            self.range_cache.invalidate();
            const receipt = writer.commit(.{ .verify_readback = true }) catch |err|
                return mapAtomicToStorage(err);
            const used_clus: u32 = if (receipt.bytes_written == 0) 0 else @intCast((receipt.bytes_written + clus_bytes - 1) / clus_bytes);
            const freed_clus: u32 = if (receipt.replaced_existing) prev_clus else 0;
            self.cached_free_clusters = @min((pre_free +| freed_clus) -| used_clus, v.bpb.total_clusters);
            try writeFsInfoFreeClusters(v, self.cached_free_clusters);
            _ = self.blk.flushAll() catch |err| return mapSdToStorage(err);
            _ = self.refreshStats();
            return receipt;
        }
        pub fn writeFileAtomic(self: *Self, dir_path: []const u8, file_name_83: []const u8, data: []const u8) StorageError!Comms.CommitReceipt {
            return self.writeAtomicChunks(dir_path, file_name_83, &.{data});
        }
        pub fn readFileHead(self: *Self, abs_path: []const u8, out: []u8) StorageError!struct { read: usize, size: u32 } {
            const v = try self.volume();
            var f = v.openFile(abs_path) catch |err| return mapFatToStorage(err);
            var total: usize = 0;
            while (total < out.len) {
                const n = f.read(out[total..]) catch |err| return mapFatToStorage(err);
                if (n == 0) break;
                total += n;
            }
            return .{ .read = total, .size = f.size() };
        }
        pub fn readFile(self: *Self, abs_path: []const u8, out: []u8) StorageError!usize {
            const res = try self.readFileHead(abs_path, out);
            if (res.size > out.len) return StorageError.BufferTooSmall;
            return res.read;
        }
        pub fn readFileToBuf(self: *Self, dir: []const u8, name: []const u8, dst: []u8) StorageError!usize {
            if (dir.len == 0 or dir[0] != '/') return StorageError.InvalidPath;
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
                return StorageError.InvalidFileName;
            }
            var path_buf: [256]u8 = undefined;
            const full = joinPath(dir, name, &path_buf) orelse return StorageError.InvalidPath;
            return self.readFile(full, dst);
        }
        fn copyMediaEntry(e: Comms.DirEntry) MediaEntry {
            var m = MediaEntry{ .name_len = e.name_len, .is_dir = e.is_dir, .file_size = e.file_size };
            @memcpy(m.name_buf[0..e.name_len], e.name());
            return m;
        }
        /// List entries inside `abs_path` into caller-provided fixed slice.
        pub fn listDir(self: *Self, abs_path: []const u8, out: []MediaEntry) StorageError![]MediaEntry {
            const v = try self.volume();
            const ent = v.statPath(abs_path) catch |err| return mapFatToStorage(err);
            if (!ent.is_dir) return StorageError.NotADirectory;
            var raw_buf: [max_dir_list]Comms.DirEntry = undefined;
            const entries = v.listDir(ent.first_cluster, raw_buf[0..@min(raw_buf.len, out.len)]) catch |err|
                return mapFatToStorage(err);
            for (entries, 0..) |e, idx| out[idx] = copyMediaEntry(e);
            return out[0..entries.len];
        }
        fn listDirByExt(self: *Self, abs_path: []const u8, exts: []const []const u8, out: []MediaEntry) StorageError![]MediaEntry {
            const v = try self.volume();
            const ent = v.statPath(abs_path) catch |err| return mapFatToStorage(err);
            if (!ent.is_dir) return StorageError.NotADirectory;
            var raw_buf: [max_dir_list]Comms.DirEntry = undefined;
            const entries = v.listDir(ent.first_cluster, &raw_buf) catch |err| return mapFatToStorage(err);
            var count: usize = 0;
            for (entries) |e| {
                if (count >= out.len) break;
                if (e.is_dir or !hasAnyExtIgnoreCase(e.name(), exts)) continue;
                out[count] = copyMediaEntry(e);
                count += 1;
            }
            return out[0..count];
        }
        pub fn listBooks(self: *Self, out: []MediaEntry) StorageError![]MediaEntry {
            return self.listDirByExt(dir_books, &.{ ".EPUB", ".CBZ", ".RBOOK", ".TXT" }, out);
        }
        pub fn statFileSize(self: *Self, abs_path: []const u8) StorageError!u32 {
            return sd_stream_io.StreamIo(Comms).statFileSize(try self.volume(), abs_path);
        }
        pub fn readFileRange(self: *Self, abs_path: []const u8, offset: u64, dst: []u8) StorageError!usize {
            return sd_stream_io.StreamIo(Comms).readFileRangeCached(try self.volume(), &self.range_cache, abs_path, offset, dst);
        }
        pub fn openTempRandomWriter(self: *Self, dir_path: []const u8) StorageError!sd_stream_io.StreamIo(Comms).RandomTempWriter {
            self.range_cache.invalidate();
            const seq = self.temp_seq;
            self.temp_seq +%= 1;
            return sd_stream_io.StreamIo(Comms).RandomTempWriter.begin(try self.volume(), dir_path, seq);
        }
        pub fn commitTempSwap(self: *Self, dir_path: []const u8, temp_name: []const u8, target_name: []const u8, orig_name: []const u8) StorageError!void {
            self.range_cache.invalidate();
            const v = try self.volume();
            try sd_stream_io.StreamIo(Comms).commitTempSwap(v, dir_path, temp_name, target_name, orig_name);
            self.cached_free_clusters = self.queryFreeClusters() catch self.cached_free_clusters;
            _ = self.blk.flushAll() catch |err| return mapSdToStorage(err);
            _ = self.refreshStats();
        }
        pub fn listMusic(self: *Self, out: []MediaEntry) StorageError![]MediaEntry {
            return self.listDirByExt(dir_music, &.{ ".WAV", ".FLAC", ".MP3" }, out);
        }
        pub fn listCamera(self: *Self, out: []MediaEntry) StorageError![]MediaEntry {
            return self.listDirByExt(dir_camera, &.{ ".JPG", ".PGM" }, out);
        }
        pub fn wipeStateFiles(self: *Self) StorageError!u8 {
            const v = try self.volume();
            if (v.io.isWriteProtected(v.io.ptr)) return StorageError.WriteProtected;
            const paths = [_][]const u8{ dir_state ++ "/" ++ file_reader_state, dir_state ++ "/" ++ file_dap_state, dir_state ++ "/" ++ file_recent_state };
            var deleted: u8 = 0;
            for (paths) |p| {
                _ = self.deleteFile(p) catch |err| switch (err) {
                    StorageError.NotFound => continue,
                    else => return err,
                };
                deleted += 1;
            }
            return deleted;
        }
        pub fn deleteFile(self: *Self, abs_path: []const u8) StorageError!u32 {
            const v = try self.volume();
            if (abs_path.len < 2 or abs_path[0] != '/') return StorageError.InvalidPath;
            if (v.io.isWriteProtected(v.io.ptr)) return StorageError.WriteProtected;
            const slash = std.mem.lastIndexOfScalar(u8, abs_path, '/') orelse return StorageError.InvalidPath;
            const dir_path = if (slash == 0) "/" else abs_path[0..slash];
            const fname = abs_path[slash + 1 ..];
            var short_name: [11]u8 = undefined;
            Comms.fat32_atomic.encodeShortName83(fname, &short_name) catch
                return StorageError.InvalidFileName;
            const dir_ent = v.statPath(dir_path) catch |err| return mapFatToStorage(err);
            if (!dir_ent.is_dir) return StorageError.NotADirectory;
            self.range_cache.invalidate();
            const freed = try deleteEntryInDir(v, dir_ent.first_cluster, &short_name);
            self.cached_free_clusters = @min(self.cached_free_clusters +| freed, v.bpb.total_clusters);
            try writeFsInfoFreeClusters(v, self.cached_free_clusters);
            _ = self.blk.flushAll() catch |err| return mapSdToStorage(err);
            _ = self.refreshStats();
            return freed;
        }
        pub fn saveCameraJpg(self: *Self, req_path: []const u8, jpeg_bytes: []const u8) StorageError!u32 {
            if (jpeg_bytes.len < 4 or jpeg_bytes[0] != 0xFF or jpeg_bytes[1] != 0xD8) return StorageError.CorruptState;
            var name_buf: [12]u8 = undefined;
            const file_name = normalizeCameraNameExt(req_path, ".JPG", &name_buf);
            const receipt = try self.writeFileAtomic(dir_camera, file_name, jpeg_bytes);
            return @max(@as(u32, 1), (receipt.bytes_written + 1023) / 1024);
        }
        pub fn saveCameraPgm(self: *Self, req_path: []const u8, width: u16, height: u16, pixels: []const u8) StorageError!u32 {
            const expected: usize = @as(usize, width) * @as(usize, height);
            if (expected == 0 or pixels.len < expected) return StorageError.BufferTooSmall;
            var hdr_buf: [32]u8 = undefined;
            const hdr = try formatPgmHeader(&hdr_buf, width, height);
            var name_buf: [12]u8 = undefined;
            const file_name = normalizeCameraPgmName(req_path, &name_buf);
            const receipt = try self.writeAtomicChunks(dir_camera, file_name, &.{ hdr, pixels[0..expected] });
            return @max(@as(u32, 1), (receipt.bytes_written + 1023) / 1024);
        }
        pub fn readCameraPgm(self: *Self, abs_path: []const u8, out_buf: []u8) StorageError!struct { header: PgmHeader, total_bytes: usize } {
            const n = try self.readFile(abs_path, out_buf);
            const hdr = parsePgmHeader(out_buf[0..n]) orelse return StorageError.CorruptState;
            return .{ .header = hdr, .total_bytes = n };
        }
        fn saveState(self: *Self, comptime Rec: type, file_name: []const u8, rec: *const Rec) StorageError!void {
            var wire: [Rec.wire_size]u8 = undefined;
            rec.encode(&wire);
            _ = try self.writeFileAtomic(dir_state, file_name, &wire);
        }
        fn loadState(self: *Self, comptime Rec: type, abs_path: []const u8) StorageError!Rec {
            var wire: [Rec.wire_size]u8 = undefined;
            const n = try self.readFile(abs_path, &wire);
            return Rec.decode(wire[0..n]);
        }
        pub fn saveReaderState(self: *Self, rec: *const ReaderStateRecord) StorageError!void {
            return self.saveState(ReaderStateRecord, file_reader_state, rec);
        }
        pub fn loadReaderState(self: *Self) StorageError!ReaderStateRecord {
            return self.loadState(ReaderStateRecord, "/STATE/READER.BIN");
        }
        pub fn saveDapState(self: *Self, rec: *const DapStateRecord) StorageError!void {
            return self.saveState(DapStateRecord, file_dap_state, rec);
        }
        pub fn loadDapState(self: *Self) StorageError!DapStateRecord {
            return self.loadState(DapStateRecord, "/STATE/DAP.BIN");
        }
        pub fn saveRecentState(self: *Self, rec: *const RecentStateRecord) StorageError!void {
            return self.saveState(RecentStateRecord, file_recent_state, rec);
        }
        pub fn loadRecentState(self: *Self) StorageError!RecentStateRecord {
            return self.loadState(RecentStateRecord, "/STATE/RECENT.BIN");
        }
        pub fn bindCameraCaptureSink(
            comptime TargetSink: type,
            ctx: *struct { storage: *Self, provider: CameraFrameProvider },
        ) TargetSink {
            const WriteFn = @typeInfo(@FieldType(TargetSink, "write_fn")).pointer.child;
            const ReqT = @typeInfo(WriteFn).@"fn".params[1].type.?;
            const ErrT = @typeInfo(@typeInfo(WriteFn).@"fn".return_type.?).error_union.error_set;
            const Glue = struct {
                fn writeFn(raw: ?*anyopaque, req: ReqT) ErrT!u32 {
                    const bind_ctx: *@TypeOf(ctx.*) = @ptrCast(@alignCast(raw orelse return ErrT.CaptureUnavailable));
                    if (!bind_ctx.storage.isMounted()) return ErrT.SdNotMounted;
                    const frame = bind_ctx.provider.getFrame(bind_ctx.provider.ptr) orelse
                        return ErrT.CaptureUnavailable;
                    return bind_ctx.storage.saveCameraPgm(req.path, frame.width, frame.height, frame.pixels) catch |err| switch (err) {
                        StorageError.CardNotPresent, StorageError.NotMounted, StorageError.HotEjectLatched => ErrT.SdNotMounted,
                        StorageError.DiskFull, StorageError.DirectoryFull => ErrT.StorageFull,
                        else => ErrT.CaptureUnavailable,
                    };
                }
            };
            return .{ .ctx = @ptrCast(ctx), .write_fn = Glue.writeFn };
        }
        fn isValidFsInfo(sec: *const [SECTOR_SIZE]u8) bool {
            return std.mem.readInt(u32, sec[0..4], .little) == fsinfo_lead_sig and
                std.mem.readInt(u32, sec[fsinfo_off_struct..][0..4], .little) == fsinfo_struct_sig and
                std.mem.readInt(u32, sec[fsinfo_off_trail..][0..4], .little) == fsinfo_trail_sig;
        }
        fn readFsInfoFreeClusters(v: *FatVol) StorageError!?u32 {
            if (v.bpb.reserved_sectors < 2) return null;
            var sec: [SECTOR_SIZE]u8 = undefined;
            v.io.readSector(v.io.ptr, v.bpb.partition_lba + 1, &sec) catch return StorageError.IoFailed;
            if (!isValidFsInfo(&sec)) return null;
            const free_cnt = std.mem.readInt(u32, sec[fsinfo_off_free..][0..4], .little);
            if (free_cnt == fsinfo_unknown or free_cnt > v.bpb.total_clusters) return null;
            return free_cnt;
        }
        fn writeFsInfoFreeClusters(v: *FatVol, free_cnt: u32) StorageError!void {
            if (v.bpb.reserved_sectors < 2) return;
            const lba = v.bpb.partition_lba + 1;
            var sec: [SECTOR_SIZE]u8 = undefined;
            v.io.readSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
            if (!isValidFsInfo(&sec)) return;
            std.mem.writeInt(u32, sec[fsinfo_off_free..][0..4], free_cnt, .little);
            v.io.writeSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
        }
        fn scanFat0(v: *FatVol, stop_on_first: bool) StorageError!u32 {
            var count: u32 = 0;
            var sec_buf: [SECTOR_SIZE]u8 = undefined;
            const max_clus: u64 = @as(u64, v.bpb.total_clusters) + 2;
            for (0..v.bpb.fat_size_sectors) |fat_sec_idx| {
                const fat_sec: u32 = @intCast(fat_sec_idx);
                const base_clus: u64 = @as(u64, fat_sec) * 128;
                if (base_clus >= max_clus) break;
                v.io.readSector(v.io.ptr, v.bpb.fat_start_lba + fat_sec, &sec_buf) catch
                    return StorageError.IoFailed;
                for (0..128) |idx| {
                    const clus = base_clus + idx;
                    if (clus < 2) continue;
                    if (clus >= max_clus) break;
                    if ((std.mem.readInt(u32, sec_buf[idx * 4 ..][0..4], .little) & 0x0FFF_FFFF) == 0) {
                        if (stop_on_first) return @intCast(clus);
                        count += 1;
                    }
                }
            }
            if (stop_on_first) return StorageError.DiskFull;
            return count;
        }
        fn scanFreeClustersBatched(v: *FatVol) StorageError!u32 {
            return scanFat0(v, false);
        }
        fn allocCluster(v: *FatVol) StorageError!u32 {
            const chosen = try scanFat0(v, true);
            try writeFatAll(v, chosen, 0x0FFF_FFFF);
            return chosen;
        }
        fn writeFatAll(v: *FatVol, cluster: u32, val_28: u32) StorageError!void {
            const byte_off: u64 = @as(u64, cluster) * 4;
            const sec_off: u32 = @intCast(byte_off / SECTOR_SIZE);
            const ent_off: usize = @intCast(byte_off % SECTOR_SIZE);
            if (sec_off >= v.bpb.fat_size_sectors) return StorageError.BadCluster;
            var sec: [SECTOR_SIZE]u8 = undefined;
            for (0..v.bpb.num_fats) |copy_idx| {
                const copy: u8 = @intCast(copy_idx);
                const lba = v.bpb.fat_start_lba + @as(u32, copy) * v.bpb.fat_size_sectors + sec_off;
                v.io.readSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
                const prev = std.mem.readInt(u32, sec[ent_off..][0..4], .little);
                const next = (prev & 0xF000_0000) | (val_28 & 0x0FFF_FFFF);
                std.mem.writeInt(u32, sec[ent_off..][0..4], next, .little);
                v.io.writeSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
            }
        }
        fn zeroTailSectors(v: *FatVol, base_lba: u32) StorageError!void {
            const zero: [SECTOR_SIZE]u8 = @splat(0);
            var s: u32 = 1;
            while (s < v.bpb.sectors_per_cluster) : (s += 1) {
                v.io.writeSector(v.io.ptr, base_lba + s, &zero) catch return StorageError.IoFailed;
            }
        }
        fn createSubdir(v: *FatVol, parent_cluster: u32, short_name: *const [11]u8) StorageError!u32 {
            const new_clus = try allocCluster(v);
            errdefer _ = freeChain(v, new_clus) catch {};
            const base_lba = v.bpb.clusterToLba(new_clus) catch return StorageError.BadCluster;
            var sec: [SECTOR_SIZE]u8 = @splat(0);
            writeDirEntryBytes(sec[0..32], ".          ", 0x10, new_clus, 0);
            const dotdot: u32 = if (parent_cluster == v.bpb.root_cluster) 0 else parent_cluster;
            writeDirEntryBytes(sec[32..64], "..         ", 0x10, dotdot, 0);
            v.io.writeSector(v.io.ptr, base_lba, &sec) catch return StorageError.IoFailed;
            try zeroTailSectors(v, base_lba);
            try insertDirEntry(v, parent_cluster, short_name, 0x10, new_clus, 0);
            return new_clus;
        }
        fn insertDirEntry(v: *FatVol, dir_cluster: u32, short_name: *const [11]u8, attr: u8, first_cluster: u32, file_size: u32) StorageError!void {
            var cur: ?u32 = dir_cluster;
            var last_clus: u32 = dir_cluster;
            var sec: [SECTOR_SIZE]u8 = undefined;
            while (cur) |clus| {
                last_clus = clus;
                const base_lba = v.bpb.clusterToLba(clus) catch return StorageError.BadCluster;
                for (0..v.bpb.sectors_per_cluster) |s_idx| {
                    const s: u32 = @intCast(s_idx);
                    const lba = base_lba + s;
                    v.io.readSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
                    var off: usize = 0;
                    while (off < SECTOR_SIZE) : (off += 32) {
                        if (sec[off] == 0x00 or sec[off] == 0xE5) {
                            writeDirEntryBytes(sec[off .. off + 32], short_name, attr, first_cluster, file_size);
                            v.io.writeSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
                            return;
                        }
                    }
                }
                cur = v.nextCluster(clus) catch |err| return mapFatToStorage(err);
            }
            const ext = try allocCluster(v);
            try writeFatAll(v, last_clus, ext);
            const ext_lba = v.bpb.clusterToLba(ext) catch return StorageError.BadCluster;
            @memset(&sec, 0);
            writeDirEntryBytes(sec[0..32], short_name, attr, first_cluster, file_size);
            v.io.writeSector(v.io.ptr, ext_lba, &sec) catch return StorageError.IoFailed;
            try zeroTailSectors(v, ext_lba);
        }
        fn deleteEntryInDir(v: *FatVol, dir_cluster: u32, short_name: *const [11]u8) StorageError!u32 {
            var cur: ?u32 = dir_cluster;
            var sec: [SECTOR_SIZE]u8 = undefined;
            while (cur) |clus| {
                const base_lba = v.bpb.clusterToLba(clus) catch return StorageError.BadCluster;
                for (0..v.bpb.sectors_per_cluster) |s_idx| {
                    const s: u32 = @intCast(s_idx);
                    const lba = base_lba + s;
                    v.io.readSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
                    var off: usize = 0;
                    while (off < SECTOR_SIZE) : (off += 32) {
                        const ent = sec[off .. off + 32];
                        if (ent[0] == 0x00) return StorageError.NotFound;
                        if (ent[0] == 0xE5 or ent[11] == 0x0F or (ent[11] & 0x08) != 0) continue;
                        if (std.mem.eql(u8, ent[0..11], short_name)) {
                            if ((ent[11] & 0x10) != 0) return StorageError.IsADirectory;
                            const hi: u32 = std.mem.readInt(u16, ent[20..22], .little);
                            const lo: u32 = std.mem.readInt(u16, ent[26..28], .little);
                            const first_clus = (hi << 16) | lo;
                            ent[0] = 0xE5;
                            v.io.writeSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
                            if (first_clus >= 2) {
                                return freeChain(v, first_clus);
                            }
                            return 0;
                        }
                    }
                }
                cur = v.nextCluster(clus) catch |err| return mapFatToStorage(err);
            }
            return StorageError.NotFound;
        }
        fn freeChain(v: *FatVol, start_cluster: u32) StorageError!u32 {
            var freed: u32 = 0;
            var cur: ?u32 = start_cluster;
            while (cur) |clus| {
                if (clus < 2 or clus - 2 >= v.bpb.total_clusters) break;
                const next = v.nextCluster(clus) catch null;
                try writeFatAll(v, clus, 0);
                freed += 1;
                cur = next;
                if (freed > v.bpb.total_clusters) break;
            }
            return freed;
        }
        fn mapSdToStorage(err: Comms.SdError) StorageError {
            return switch (err) {
                error.CardNotPresent => error.CardNotPresent,
                error.HotEjectLatched => error.HotEjectLatched,
                error.WriteProtected => error.WriteProtected,
                error.NotInitialized => error.NotMounted,
                error.InvalidCsd, error.OutOfRange, error.IoFailed => error.IoFailed,
            };
        }
        fn mapFatToStorage(err: Comms.Fat32Error) StorageError {
            return switch (err) {
                error.IoFailed => error.IoFailed,
                error.InvalidBootSector, error.UnsupportedSectorSize, error.InvalidBpb => error.InvalidFilesystem,
                error.BadCluster, error.ClusterLoopDetected => error.BadCluster,
                error.InvalidPath => error.InvalidPath,
                error.NotFound => error.NotFound,
                error.NotADirectory => error.NotADirectory,
                error.IsADirectory => error.IsADirectory,
            };
        }
        fn mapAtomicToStorage(err: Comms.AtomicError) StorageError {
            return switch (err) {
                error.WriteProtected => error.WriteProtected,
                error.DiskFull => error.DiskFull,
                error.CrcMismatch => error.CrcMismatch,
                error.InvalidFileName => error.InvalidFileName,
                error.DirectoryFull => error.DirectoryFull,
                error.NotOpen, error.AlreadyFinalized, error.Faulted => error.IoFailed,
                else => |e| mapFatToStorage(e),
            };
        }
    };
}
fn writeDirEntryBytes(dst: []u8, short_name: *const [11]u8, attr: u8, first_cluster: u32, file_size: u32) void {
    @memset(dst, 0);
    @memcpy(dst[0..11], short_name);
    dst[11] = attr;
    std.mem.writeInt(u16, dst[20..22], @truncate(first_cluster >> 16), .little);
    std.mem.writeInt(u16, dst[26..28], @truncate(first_cluster & 0xFFFF), .little);
    std.mem.writeInt(u32, dst[28..32], file_size, .little);
}
fn bytesToMibCeil(bytes: u64) u32 {
    if (bytes == 0) return 0;
    return @intCast(@min((bytes + (1024 * 1024) - 1) / (1024 * 1024), std.math.maxInt(u32)));
}
fn hasAnyExtIgnoreCase(name: []const u8, exts: []const []const u8) bool {
    for (exts) |ext| {
        if (name.len > ext.len and std.ascii.eqlIgnoreCase(name[name.len - ext.len ..], ext)) return true;
    }
    return false;
}
test "wav_parser sub-module tests" {
    _ = wav_parser;
}

test "PGM header codec and camera 8.3 filename normalization" {
    var hdr_buf: [32]u8 = undefined;
    const hdr = try formatPgmHeader(&hdr_buf, 16, 8);
    try std.testing.expectEqualStrings("P5\n16 8\n255\n", hdr);

    var img: [32 + 128]u8 = @splat(0x7F);
    @memcpy(img[0..hdr.len], hdr);
    const parsed = parsePgmHeader(img[0 .. hdr.len + 128]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 16), parsed.width);
    try std.testing.expectEqual(@as(u16, 8), parsed.height);
    try std.testing.expectEqual(@as(u8, 255), parsed.max_val);
    try std.testing.expectEqual(hdr.len, parsed.data_offset);

    // Truncated pixel payload is rejected.
    try std.testing.expect(parsePgmHeader(img[0 .. hdr.len + 10]) == null);

    var nbuf: [12]u8 = undefined;
    try std.testing.expectEqualStrings("IMG_0001.JPG", normalizeCameraPhotoName("/DCIM/RA8CAM/img_0001.jpg", &nbuf));
    try std.testing.expectEqualStrings("IMG_0002.PGM", normalizeCameraPhotoName("/DCIM/RA8CAM/img_0002.pgm", &nbuf));
    try std.testing.expectEqualStrings("CAPTURE0.JPG", normalizeCameraPhotoName("capture01234", &nbuf));
    try std.testing.expectEqualStrings("IMG_0001.PGM", normalizeCameraPgmName("/DCIM/RA8CAM/img_0001.jpg", &nbuf));
    try std.testing.expectEqualStrings("CAPTURE0.PGM", normalizeCameraPgmName("capture01234.pgm", &nbuf));
}

test "Reader, DAP, and Launcher state records round-trip and reject CRC-32 corruption" {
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
    r_wire[12] ^= 0x01;
    try std.testing.expectError(StorageError.CrcMismatch, ReaderStateRecord.decode(&r_wire));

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
    try std.testing.expectError(StorageError.CrcMismatch, DapStateRecord.decode(&d_wire));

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
    try std.testing.expectError(StorageError.CrcMismatch, RecentStateRecord.decode(&rec_wire));
}

test "SdStorageService exercises real FAT32 BPB, FSInfo, ensureDir, atomic PGM/state R/W, delete, and hot-eject" {
    const TestComms = struct {
        pub const BusError = error{ IoError, Timeout, NotReady, BufferFull, MediaRemoved, OutOfRange, WriteProtected };
        pub const SdError = error{ CardNotPresent, HotEjectLatched, NotInitialized, WriteProtected, InvalidCsd, OutOfRange, IoFailed };
        pub const Fat32Error = error{ IoFailed, InvalidBootSector, UnsupportedSectorSize, InvalidBpb, BadCluster, ClusterLoopDetected, InvalidPath, NotFound, NotADirectory, IsADirectory };
        pub const AtomicError = Fat32Error || error{ WriteProtected, DiskFull, CrcMismatch, InvalidFileName, DirectoryFull, NotOpen, AlreadyFinalized, Faulted };
        pub const MountOptions = struct { enforce_min_fat32_clusters: bool = true };
        pub const CommitOptions = struct { expected_crc32: ?u32 = null, verify_readback: bool = true };
        pub const CommitReceipt = struct { bytes_written: u32, crc32: u32, first_cluster: u32, replaced_existing: bool };

        pub const BlockIo = struct {
            ptr: *anyopaque,
            isCardInserted: *const fn (*anyopaque) bool,
            isWriteProtected: *const fn (*anyopaque) bool,
            readCidCsd: *const fn (*anyopaque, *[16]u8, *[16]u8) BusError!void,
            readSector: *const fn (*anyopaque, u32, *[SECTOR_SIZE]u8) BusError!void,
            writeSector: *const fn (*anyopaque, u32, *const [SECTOR_SIZE]u8) BusError!void,
            syncHardware: ?*const fn (*anyopaque) BusError!void = null,
        };

        pub const DirEntry = struct {
            name_buf: [128]u8 = @splat(0),
            name_len: u8 = 0,
            is_dir: bool = false,
            first_cluster: u32 = 0,
            file_size: u32 = 0,
            pub fn name(self: *const @This()) []const u8 {
                return self.name_buf[0..self.name_len];
            }
        };

        pub const Fat32Bpb = struct {
            partition_lba: u32 = 0,
            bytes_per_sector: u16 = 512,
            sectors_per_cluster: u8 = 1,
            reserved_sectors: u16 = 4,
            num_fats: u8 = 2,
            fat_size_sectors: u32 = 2,
            root_cluster: u32 = 2,
            total_sectors: u32 = 128,
            fat_start_lba: u32 = 4,
            data_start_lba: u32 = 8,
            total_clusters: u32 = 120,
            pub fn clusterToLba(self: @This(), clus: u32) Fat32Error!u32 {
                if (clus < 2 or clus - 2 >= self.total_clusters) return Fat32Error.BadCluster;
                return self.data_start_lba + (clus - 2) * self.sectors_per_cluster;
            }
            pub fn clusterSizeBytes(self: @This()) u32 {
                return @as(u32, self.sectors_per_cluster) * @as(u32, SECTOR_SIZE);
            }
        };

        pub fn SdhiBlockDevice(comptime _: usize) type {
            return struct {
                io: BlockIo,
                initialized: bool = false,
                pub fn init(io: BlockIo) @This() {
                    return .{ .io = io };
                }
                pub fn mount(self: *@This()) SdError!void {
                    if (!self.io.isCardInserted(self.io.ptr)) return SdError.CardNotPresent;
                    var cid: [16]u8 = undefined;
                    var csd: [16]u8 = undefined;
                    self.io.readCidCsd(self.io.ptr, &cid, &csd) catch return SdError.IoFailed;
                    self.initialized = true;
                }
                pub fn readSector(self: *@This(), lba: u32, out: *[SECTOR_SIZE]u8) SdError!void {
                    if (!self.initialized) return SdError.NotInitialized;
                    self.io.readSector(self.io.ptr, lba, out) catch return SdError.IoFailed;
                }
                pub fn writeSector(self: *@This(), lba: u32, data: *const [SECTOR_SIZE]u8) SdError!void {
                    if (!self.initialized) return SdError.NotInitialized;
                    self.io.writeSector(self.io.ptr, lba, data) catch return SdError.IoFailed;
                }
                pub fn flushAll(self: *@This()) SdError!usize {
                    if (!self.initialized) return SdError.NotInitialized;
                    if (self.io.syncHardware) |f| f(self.io.ptr) catch return SdError.IoFailed;
                    return 0;
                }
            };
        }

        pub const Fat32File = struct {
            vol: *Fat32Volume,
            cur_cluster: ?u32,
            sec_in_clus: u32 = 0,
            byte_in_sec: usize = 0,
            rem: u32,
            pub fn size(self: *const @This()) u32 {
                return self.rem;
            }
            pub fn read(self: *@This(), out: []u8) Fat32Error!usize {
                var got: usize = 0;
                while (got < out.len and self.rem > 0) {
                    const clus = self.cur_cluster orelse break;
                    const lba = try self.vol.bpb.clusterToLba(clus);
                    var sec: [SECTOR_SIZE]u8 = undefined;
                    self.vol.io.readSector(self.vol.io.ptr, lba + self.sec_in_clus, &sec) catch return Fat32Error.IoFailed;
                    const take = @min(@min(SECTOR_SIZE - self.byte_in_sec, out.len - got), self.rem);
                    @memcpy(out[got .. got + take], sec[self.byte_in_sec .. self.byte_in_sec + take]);
                    got += take;
                    self.rem -= @intCast(take);
                    self.byte_in_sec += take;
                    if (self.byte_in_sec == SECTOR_SIZE) {
                        self.byte_in_sec = 0;
                        self.sec_in_clus += 1;
                        if (self.sec_in_clus >= self.vol.bpb.sectors_per_cluster) {
                            self.sec_in_clus = 0;
                            self.cur_cluster = try self.vol.nextCluster(clus);
                        }
                    }
                }
                return got;
            }
        };

        pub const Fat32Volume = struct {
            io: BlockIo,
            bpb: Fat32Bpb = .{},
            sector_buf: [SECTOR_SIZE]u8 = @splat(0),
            pub fn mount(io: BlockIo, _: MountOptions) Fat32Error!@This() {
                var v = @This(){ .io = io };
                io.readSector(io.ptr, 0, &v.sector_buf) catch return Fat32Error.IoFailed;
                if (v.sector_buf[510] != 0x55 or v.sector_buf[511] != 0xAA) return Fat32Error.InvalidBootSector;
                const spc = v.sector_buf[13];
                const rsvd = std.mem.readInt(u16, v.sector_buf[14..16], .little);
                const nfats = v.sector_buf[16];
                const tot = std.mem.readInt(u32, v.sector_buf[32..36], .little);
                const fsz = std.mem.readInt(u32, v.sector_buf[36..40], .little);
                const root = std.mem.readInt(u32, v.sector_buf[44..48], .little);
                const data_start = rsvd + @as(u32, nfats) * fsz;
                v.bpb = .{
                    .partition_lba = 0,
                    .sectors_per_cluster = spc,
                    .reserved_sectors = rsvd,
                    .num_fats = nfats,
                    .fat_size_sectors = fsz,
                    .root_cluster = root,
                    .total_sectors = tot,
                    .fat_start_lba = rsvd,
                    .data_start_lba = data_start,
                    .total_clusters = (tot - data_start) / spc,
                };
                return v;
            }
            pub fn nextCluster(self: *@This(), clus: u32) Fat32Error!?u32 {
                const sec_off: u32 = @intCast((clus * 4) / SECTOR_SIZE);
                const ent_off: usize = @intCast((clus * 4) % SECTOR_SIZE);
                self.io.readSector(self.io.ptr, self.bpb.fat_start_lba + sec_off, &self.sector_buf) catch return Fat32Error.IoFailed;
                const raw = std.mem.readInt(u32, self.sector_buf[ent_off..][0..4], .little) & 0x0FFF_FFFF;
                if (raw >= 0x0FFF_FFF8) return null;
                if (raw < 2) return Fat32Error.BadCluster;
                return raw;
            }
            pub fn listDir(self: *@This(), dir_clus: u32, out: []DirEntry) Fat32Error![]DirEntry {
                const lfn_offs = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
                var cnt: usize = 0;
                var cur: ?u32 = dir_clus;
                var lfn_buf: [260]u8 = @splat(0);
                var lfn_len: usize = 0;
                var lfn_valid = false;
                var lfn_csum: u8 = 0;
                while (cur) |c| {
                    const base = try self.bpb.clusterToLba(c);
                    for (0..self.bpb.sectors_per_cluster) |s_idx| {
                        const s: u32 = @intCast(s_idx);
                        self.io.readSector(self.io.ptr, base + s, &self.sector_buf) catch return Fat32Error.IoFailed;
                        var off: usize = 0;
                        while (off < SECTOR_SIZE) : (off += 32) {
                            const ent = self.sector_buf[off .. off + 32];
                            if (ent[0] == 0x00) return out[0..cnt];
                            if (ent[0] == 0xE5) {
                                lfn_valid = false;
                                continue;
                            }
                            if (ent[11] == 0x0F) {
                                const ord = ent[0];
                                const seq = ord & 0x1F;
                                if (seq >= 1 and seq <= 20) {
                                    if ((ord & 0x40) != 0) {
                                        @memset(&lfn_buf, 0);
                                        lfn_len = 0;
                                        lfn_valid = true;
                                        lfn_csum = ent[13];
                                    }
                                    if (lfn_valid and ent[13] == lfn_csum) {
                                        const bp: usize = @as(usize, seq - 1) * 13;
                                        for (lfn_offs, 0..) |co, ci| {
                                            const ch = std.mem.readInt(u16, ent[co..][0..2], .little);
                                            if (ch == 0x0000 or ch == 0xFFFF) break;
                                            if (bp + ci < lfn_buf.len) {
                                                lfn_buf[bp + ci] = @truncate(ch);
                                                if (bp + ci + 1 > lfn_len) lfn_len = bp + ci + 1;
                                            }
                                        }
                                    } else lfn_valid = false;
                                } else lfn_valid = false;
                                continue;
                            }
                            if ((ent[11] & 0x08) != 0) {
                                lfn_valid = false;
                                continue;
                            }
                            var item = DirEntry{
                                .is_dir = (ent[11] & 0x10) != 0,
                                .first_cluster = (@as(u32, std.mem.readInt(u16, ent[20..22], .little)) << 16) | std.mem.readInt(u16, ent[26..28], .little),
                                .file_size = std.mem.readInt(u32, ent[28..32], .little),
                            };
                            var sum: u8 = 0;
                            for (ent[0..11]) |b| sum = ((sum & 1) << 7) +% (sum >> 1) +% b;
                            if (lfn_valid and sum == lfn_csum) {
                                const lfn_s = lfn_buf[0..lfn_len];
                                const ln = @min(lfn_s.len, item.name_buf.len);
                                @memcpy(item.name_buf[0..ln], lfn_s[0..ln]);
                                item.name_len = @intCast(ln);
                            } else {
                                const bname = std.mem.trimEnd(u8, ent[0..8], " ");
                                const ext = std.mem.trimEnd(u8, ent[8..11], " ");
                                var d: usize = 0;
                                @memcpy(item.name_buf[0..bname.len], bname);
                                d += bname.len;
                                if (ext.len > 0) {
                                    item.name_buf[d] = '.';
                                    d += 1;
                                    @memcpy(item.name_buf[d .. d + ext.len], ext);
                                    d += ext.len;
                                }
                                item.name_len = @intCast(d);
                            }
                            lfn_valid = false;
                            if (std.mem.eql(u8, item.name(), ".") or std.mem.eql(u8, item.name(), "..")) continue;
                            if (cnt < out.len) {
                                out[cnt] = item;
                                cnt += 1;
                            }
                        }
                    }
                    cur = try self.nextCluster(c);
                }
                return out[0..cnt];
            }
            pub fn statPath(self: *@This(), path: []const u8) Fat32Error!DirEntry {
                var cur = DirEntry{ .is_dir = true, .first_cluster = self.bpb.root_cluster };
                var it = std.mem.splitScalar(u8, path[1..], '/');
                var buf: [32]DirEntry = undefined;
                while (it.next()) |seg| {
                    if (seg.len == 0) continue;
                    const items = try self.listDir(cur.first_cluster, &buf);
                    var hit: ?DirEntry = null;
                    for (items) |e| {
                        if (std.ascii.eqlIgnoreCase(e.name(), seg)) {
                            hit = e;
                            break;
                        }
                    }
                    cur = hit orelse return Fat32Error.NotFound;
                }
                return cur;
            }
            pub fn openFile(self: *@This(), path: []const u8) Fat32Error!Fat32File {
                const e = try self.statPath(path);
                if (e.is_dir) return Fat32Error.IsADirectory;
                return .{ .vol = self, .cur_cluster = if (e.file_size > 0) e.first_cluster else null, .rem = e.file_size };
            }
        };

        pub const fat32_atomic = struct {
            pub fn encodeShortName83(name: []const u8, out: *[11]u8) AtomicError!void {
                @memset(out, ' ');
                const dot = std.mem.indexOfScalar(u8, name, '.');
                const stem = if (dot) |d| name[0..d] else name;
                const ext = if (dot) |d| name[d + 1 ..] else "";
                if (stem.len == 0 or stem.len > 8 or ext.len > 3) return AtomicError.InvalidFileName;
                for (stem, 0..) |c, i| out[i] = std.ascii.toUpper(c);
                for (ext, 0..) |c, i| out[8 + i] = std.ascii.toUpper(c);
            }
            pub fn cleanupOrphanTemps(_: *Fat32Volume, _: []const u8) AtomicError!u32 {
                return 0;
            }
        };

        pub const AtomicFileWriter = struct {
            vol: *Fat32Volume,
            dir_cluster: u32,
            short: [11]u8,
            first_clus: u32 = 0,
            cur_clus: u32 = 0,
            sec_in_clus: u32 = 0,
            byte_in_sec: usize = 0,
            stage: [SECTOR_SIZE]u8 = @splat(0),
            written: u32 = 0,
            crc: std.hash.Crc32 = std.hash.Crc32.init(),

            pub fn begin(vol: *Fat32Volume, dir_path: []const u8, fname: []const u8, _: u16) AtomicError!@This() {
                const de = try vol.statPath(dir_path);
                var sh: [11]u8 = undefined;
                try fat32_atomic.encodeShortName83(fname, &sh);
                return .{ .vol = vol, .dir_cluster = de.first_cluster, .short = sh };
            }
            fn allocOne(self: *@This()) AtomicError!u32 {
                var sec: [SECTOR_SIZE]u8 = undefined;
                for (2..self.vol.bpb.total_clusters + 2) |c_idx| {
                    const c: u32 = @intCast(c_idx);
                    const so: u32 = @intCast((c * 4) / SECTOR_SIZE);
                    const eo: usize = @intCast((c * 4) % SECTOR_SIZE);
                    self.vol.io.readSector(self.vol.io.ptr, self.vol.bpb.fat_start_lba + so, &sec) catch return AtomicError.IoFailed;
                    if ((std.mem.readInt(u32, sec[eo..][0..4], .little) & 0x0FFF_FFFF) == 0) {
                        std.mem.writeInt(u32, sec[eo..][0..4], 0x0FFF_FFFF, .little);
                        self.vol.io.writeSector(self.vol.io.ptr, self.vol.bpb.fat_start_lba + so, &sec) catch return AtomicError.IoFailed;
                        return c;
                    }
                }
                return AtomicError.DiskFull;
            }
            pub fn write(self: *@This(), data: []const u8) AtomicError!void {
                var off: usize = 0;
                while (off < data.len) {
                    if (self.cur_clus == 0) {
                        self.first_clus = try self.allocOne();
                        self.cur_clus = self.first_clus;
                    } else if (self.sec_in_clus >= self.vol.bpb.sectors_per_cluster) {
                        const nxt = try self.allocOne();
                        var sec: [SECTOR_SIZE]u8 = undefined;
                        const so: u32 = @intCast((self.cur_clus * 4) / SECTOR_SIZE);
                        const eo: usize = @intCast((self.cur_clus * 4) % SECTOR_SIZE);
                        self.vol.io.readSector(self.vol.io.ptr, self.vol.bpb.fat_start_lba + so, &sec) catch return AtomicError.IoFailed;
                        std.mem.writeInt(u32, sec[eo..][0..4], nxt, .little);
                        self.vol.io.writeSector(self.vol.io.ptr, self.vol.bpb.fat_start_lba + so, &sec) catch return AtomicError.IoFailed;
                        self.cur_clus = nxt;
                        self.sec_in_clus = 0;
                    }
                    const take = @min(SECTOR_SIZE - self.byte_in_sec, data.len - off);
                    @memcpy(self.stage[self.byte_in_sec .. self.byte_in_sec + take], data[off .. off + take]);
                    self.crc.update(data[off .. off + take]);
                    self.byte_in_sec += take;
                    self.written += @intCast(take);
                    off += take;
                    if (self.byte_in_sec == SECTOR_SIZE) {
                        const lba = try self.vol.bpb.clusterToLba(self.cur_clus);
                        self.vol.io.writeSector(self.vol.io.ptr, lba + self.sec_in_clus, &self.stage) catch return AtomicError.IoFailed;
                        self.stage = @splat(0);
                        self.byte_in_sec = 0;
                        self.sec_in_clus += 1;
                    }
                }
            }
            pub fn commit(self: *@This(), _: CommitOptions) AtomicError!CommitReceipt {
                if (self.byte_in_sec > 0) {
                    const lba = try self.vol.bpb.clusterToLba(self.cur_clus);
                    self.vol.io.writeSector(self.vol.io.ptr, lba + self.sec_in_clus, &self.stage) catch return AtomicError.IoFailed;
                }
                const dir_lba = try self.vol.bpb.clusterToLba(self.dir_cluster);
                var sec: [SECTOR_SIZE]u8 = undefined;
                self.vol.io.readSector(self.vol.io.ptr, dir_lba, &sec) catch return AtomicError.IoFailed;
                var off: usize = 0;
                var replaced = false;
                while (off < SECTOR_SIZE) : (off += 32) {
                    if (std.mem.eql(u8, sec[off .. off + 11], &self.short)) {
                        writeDirEntryBytes(sec[off .. off + 32], &self.short, 0x20, self.first_clus, self.written);
                        replaced = true;
                        break;
                    }
                    if (sec[off] == 0x00 or sec[off] == 0xE5) {
                        writeDirEntryBytes(sec[off .. off + 32], &self.short, 0x20, self.first_clus, self.written);
                        break;
                    }
                }
                self.vol.io.writeSector(self.vol.io.ptr, dir_lba, &sec) catch return AtomicError.IoFailed;
                return .{ .bytes_written = self.written, .crc32 = self.crc.final(), .first_cluster = self.first_clus, .replaced_existing = replaced };
            }
            pub fn abort(_: *@This()) void {}
        };
    };

    const RamDisk = struct {
        sectors: [128][SECTOR_SIZE]u8 = @splat(@splat(0)),
        inserted: bool = true,
        wp: bool = false,
        syncs: u32 = 0,

        fn formatFat32(self: *@This()) void {
            @memset(std.mem.asBytes(&self.sectors), 0);
            // Boot sector (LBA 0): 128 sectors, 4 reserved, 2 FATs x 2 sectors, root = cluster 2, 120 data clusters.
            var b = &self.sectors[0];
            std.mem.writeInt(u16, b[11..13], 512, .little);
            b[13] = 1; // 1 sector per cluster
            std.mem.writeInt(u16, b[14..16], 4, .little); // reserved sectors
            b[16] = 2; // num FATs
            std.mem.writeInt(u32, b[32..36], 128, .little); // total sectors
            std.mem.writeInt(u32, b[36..40], 2, .little); // fat size sectors
            std.mem.writeInt(u32, b[44..48], 2, .little); // root cluster
            b[510] = 0x55;
            b[511] = 0xAA;

            // FSInfo (LBA 1): 119 free clusters (cluster 2 is root).
            var fsi = &self.sectors[1];
            std.mem.writeInt(u32, fsi[0..4], fsinfo_lead_sig, .little);
            std.mem.writeInt(u32, fsi[fsinfo_off_struct..][0..4], fsinfo_struct_sig, .little);
            std.mem.writeInt(u32, fsi[fsinfo_off_free..][0..4], 119, .little);
            std.mem.writeInt(u32, fsi[fsinfo_off_next..][0..4], 3, .little);
            std.mem.writeInt(u32, fsi[fsinfo_off_trail..][0..4], fsinfo_trail_sig, .little);

            // FAT copy 0 (LBA 4) and copy 1 (LBA 6): mark clusters 0, 1, 2 allocated.
            for ([_]usize{ 4, 6 }) |fat_lba| {
                std.mem.writeInt(u32, self.sectors[fat_lba][0..4], 0x0FFF_FFF8, .little);
                std.mem.writeInt(u32, self.sectors[fat_lba][4..8], 0x0FFF_FFFF, .little);
                std.mem.writeInt(u32, self.sectors[fat_lba][8..12], 0x0FFF_FFFF, .little);
            }
        }

        fn io(self: *@This()) TestComms.BlockIo {
            return .{
                .ptr = @ptrCast(self),
                .isCardInserted = isIns,
                .isWriteProtected = isWp,
                .readCidCsd = rCidCsd,
                .readSector = rSec,
                .writeSector = wSec,
                .syncHardware = syncFn,
            };
        }
        fn isIns(p: *anyopaque) bool {
            return @as(*const @This(), @ptrCast(@alignCast(p))).inserted;
        }
        fn isWp(p: *anyopaque) bool {
            return @as(*const @This(), @ptrCast(@alignCast(p))).wp;
        }
        fn rCidCsd(_: *anyopaque, cid: *[16]u8, csd: *[16]u8) TestComms.BusError!void {
            @memset(cid, 0x11);
            @memset(csd, 0);
            csd[0] = 0x40;
        }
        fn rSec(p: *anyopaque, lba: u32, out: *[SECTOR_SIZE]u8) TestComms.BusError!void {
            const s: *@This() = @ptrCast(@alignCast(p));
            if (!s.inserted) return TestComms.BusError.MediaRemoved;
            if (lba >= s.sectors.len) return TestComms.BusError.OutOfRange;
            out.* = s.sectors[lba];
        }
        fn wSec(p: *anyopaque, lba: u32, data: *const [SECTOR_SIZE]u8) TestComms.BusError!void {
            const s: *@This() = @ptrCast(@alignCast(p));
            if (!s.inserted) return TestComms.BusError.MediaRemoved;
            if (s.wp) return TestComms.BusError.WriteProtected;
            if (lba >= s.sectors.len) return TestComms.BusError.OutOfRange;
            s.sectors[lba] = data.*;
        }
        fn syncFn(p: *anyopaque) TestComms.BusError!void {
            @as(*@This(), @ptrCast(@alignCast(p))).syncs += 1;
        }
    };

    var disk = RamDisk{};
    disk.formatFat32();

    const Svc = SdStorageService(TestComms);
    var svc = Svc.init(disk.io());
    try svc.mount(.{ .enforce_min_fat32_clusters = false });
    try std.testing.expect(svc.isMounted());
    try std.testing.expectEqual(@as(u32, 119), svc.stats.free_clusters);

    // Camera PGM write into auto-created /DCIM/RA8CAM + readback verification.
    var pixels: [64]u8 = undefined;
    for (&pixels, 0..) |*px, idx| px.* = @intCast((idx * 3) & 0xFF);
    const kb = try svc.saveCameraPgm("/DCIM/RA8CAM/IMG_0001.JPG", 8, 8, &pixels);
    try std.testing.expectEqual(@as(u32, 1), kb);

    var listed: [8]MediaEntry = undefined;
    const cam_files = try svc.listDir("/DCIM/RA8CAM", &listed);
    try std.testing.expectEqual(@as(usize, 1), cam_files.len);
    try std.testing.expectEqualStrings("IMG_0001.PGM", cam_files[0].name());

    var pgm_buf: [256]u8 = undefined;
    const fake_jpg = [_]u8{ 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0xFF, 0xD9 };
    try std.testing.expectError(StorageError.CorruptState, svc.saveCameraJpg("/DCIM/RA8CAM/IMG_0002.JPG", "NOPE"));
    const jkb = try svc.saveCameraJpg("/DCIM/RA8CAM/IMG_0002.JPG", &fake_jpg);
    try std.testing.expectEqual(@as(u32, 1), jkb);
    var cam_listed_buf: [8]MediaEntry = undefined;
    const cam_listed = try svc.listCamera(&cam_listed_buf);
    try std.testing.expectEqual(@as(usize, 2), cam_listed.len);
    const pgm = try svc.readCameraPgm("/DCIM/RA8CAM/IMG_0001.PGM", &pgm_buf);
    try std.testing.expectEqual(@as(u16, 8), pgm.header.width);
    try std.testing.expectEqual(@as(u16, 8), pgm.header.height);
    try std.testing.expectEqualSlices(u8, &pixels, pgm_buf[pgm.header.data_offset .. pgm.header.data_offset + 64]);

    // Persist Reader, DAP, and Recent state records, then simulate cold reboot remount.
    var r_st = ReaderStateRecord{ .book_id_64 = 0xCAFE_BABE, .chapter_index = 2, .page_index = 11, .bookmark_count = 1 };
    r_st.bookmarks[0] = 11;
    r_st.setActivePath("/BOOKS/DUNE.EPUB");
    try svc.saveReaderState(&r_st);

    const d_st = DapStateRecord{ .volume_half_db = -24, .route = 1, .amp_mode = 2, .eq_preset = 4, .dac_filter = 3, .last_track_id = 7, .resume_pos_ms = 45_000 };
    try svc.saveDapState(&d_st);

    var rc_st = RecentStateRecord{ .count = 1 };
    rc_st.entries[0] = RecentEntryWire.init(3, "camera", "IMG_0001.PGM", 999);
    try svc.saveRecentState(&rc_st);

    // Cold reboot: brand new SdStorageService instance over the exact same disk bytes!
    var svc2 = Svc.init(disk.io());
    try svc2.mount(.{ .enforce_min_fat32_clusters = false });
    const r_loaded = try svc2.loadReaderState();
    try std.testing.expectEqual(@as(u64, 0xCAFE_BABE), r_loaded.book_id_64);
    try std.testing.expectEqualStrings("/BOOKS/DUNE.EPUB", r_loaded.activePath());
    const d_loaded = try svc2.loadDapState();
    try std.testing.expectEqual(@as(i16, -24), d_loaded.volume_half_db);
    const rc_loaded = try svc2.loadRecentState();
    try std.testing.expectEqualStrings("IMG_0001.PGM", rc_loaded.entries[0].label());

    // Delete persisted PGM and confirm cluster reclamation + updated free count.
    const free_before_del = svc2.cached_free_clusters;
    const freed = try svc2.deleteFile("/DCIM/RA8CAM/IMG_0001.PGM");
    try std.testing.expectEqual(@as(u32, 1), freed);
    try std.testing.expectEqual(free_before_del + 1, svc2.cached_free_clusters);

    // Stage 13: statFileSize, multi-cluster readFileRange, temp random write, verifyRbook, abort, and commitTempSwap -> .RBOOK.
    {
        const rbook_mod = @import("rbook_format.zig");
        _ = try svc2.ensureDir(dir_books);
        var cbz_data: [3000]u8 = undefined;
        for (&cbz_data, 0..) |*b, i| b.* = @truncate((i * 37) ^ 0x5A);
        _ = try svc2.writeFileAtomic(dir_books, "MANGA.CBZ", &cbz_data);
        try std.testing.expectEqual(@as(u32, 3000), try svc2.statFileSize("/BOOKS/MANGA.CBZ"));

        var range_buf: [512]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 512), try svc2.readFileRange("/BOOKS/MANGA.CBZ", 900, &range_buf));
        try std.testing.expectEqualSlices(u8, cbz_data[900 .. 900 + 512], &range_buf);
        try std.testing.expectEqual(@as(usize, 100), try svc2.readFileRange("/BOOKS/MANGA.CBZ", 2900, &range_buf));
        try std.testing.expectEqualSlices(u8, cbz_data[2900..3000], range_buf[0..100]);
        try std.testing.expectEqual(@as(usize, 0), try svc2.readFileRange("/BOOKS/MANGA.CBZ", 9999, &range_buf));

        // Abort removes temp and keeps original intact.
        var tw_abort = try svc2.openTempRandomWriter(dir_books);
        try tw_abort.writeAt(0, "PARTIAL");
        try tw_abort.syncDirEntry();
        tw_abort.abort();
        try std.testing.expectEqual(@as(u32, 3000), try svc2.statFileSize("/BOOKS/MANGA.CBZ"));

        // Write valid .RBOOK into ~OPTxxxx.TMP -> verifyRbook over readFileRange -> commitTempSwap -> MANGA.RBOOK!
        var tw = try svc2.openTempRandomWriter(dir_books);
        errdefer tw.abort();
        const page_px: [32]u8 = @splat(0x12);
        const specs = [_]rbook_mod.WritePageSpec{.{ .width = 8, .height = 8, .codec = .rle_gray4, .raw_gray4 = &page_px }};
        const prov = rbook_mod.SlicePageProvider{ .pages = &specs };
        var raw_s: [64]u8 = undefined;
        var enc_s: [128]u8 = undefined;
        const wrep = try rbook_mod.writeRbookFromPages(
            tw.rbookWriteHook(),
            .{ .panel_w = 8, .panel_h = 8, .flags = rbook_mod.FLAG_IMAGE_PAGES | rbook_mod.FLAG_RTL, .title = "Manga" },
            1,
            prov.hook(),
            &.{},
            &raw_s,
            &enc_s,
        );
        try tw.syncDirEntry();

        var tmp_path_buf: [64]u8 = undefined;
        const tmp_path = std.fmt.bufPrint(&tmp_path_buf, "/BOOKS/{s}", .{tw.name()}) catch unreachable;
        const VerifyCtx = struct {
            svc: *Svc,
            path: []const u8,
            fn readAt(raw: ?*anyopaque, off: u64, dst: []u8) bool {
                const c: *@This() = @ptrCast(@alignCast(raw.?));
                const n = c.svc.readFileRange(c.path, off, dst) catch return false;
                return n == dst.len;
            }
        };
        var vctx = VerifyCtx{ .svc = &svc2, .path = tmp_path };
        const vrep = try rbook_mod.verifyRbook(
            .{ .ctx = &vctx, .file_size = wrep.total_size, .read_at_fn = VerifyCtx.readAt },
            &enc_s,
            null,
        );
        try std.testing.expectEqual(@as(u32, 1), vrep.page_count);

        var tname: [12]u8 = undefined;
        @memcpy(&tname, tw.name());
        tw.disarm();
        try svc2.commitTempSwap(dir_books, &tname, "MANGA.RBOOK", "MANGA.CBZ");
        try std.testing.expectError(StorageError.NotFound, svc2.statFileSize("/BOOKS/MANGA.CBZ"));
        try std.testing.expectEqual(@as(u32, @intCast(wrep.total_size)), try svc2.statFileSize("/BOOKS/MANGA.RBOOK"));
        var books_buf: [8]MediaEntry = undefined;
        const books = try svc2.listBooks(&books_buf);
        try std.testing.expectEqual(@as(usize, 1), books.len);
        try std.testing.expect(std.ascii.eqlIgnoreCase(books[0].name(), "MANGA.RBOOK"));
    }

    // Hot-eject detection transitions cleanly to unmounted / stats_valid=false.
    disk.inserted = false;
    try std.testing.expectEqual(CardEvent.hot_ejected, svc2.pollCardDetect(.{ .enforce_min_fat32_clusters = false }));
    try std.testing.expect(!svc2.isMounted());
    try std.testing.expect(!svc2.stats.stats_valid);
}

test "SdStorageService listBooks, listMusic, readFileToBuf, and wipeStateFiles" {
    try std.testing.expect(hasAnyExtIgnoreCase("Dune.epub", &.{ ".EPUB", ".CBZ", ".TXT" }));
    try std.testing.expect(hasAnyExtIgnoreCase("BOOK.CBZ", &.{ ".EPUB", ".CBZ", ".TXT" }));
    try std.testing.expect(hasAnyExtIgnoreCase("notes.TxT", &.{ ".EPUB", ".CBZ", ".TXT" }));
    try std.testing.expect(!hasAnyExtIgnoreCase(".TXT", &.{ ".EPUB", ".CBZ", ".TXT" }));
    try std.testing.expect(!hasAnyExtIgnoreCase("IMAGE.PGM", &.{ ".EPUB", ".CBZ", ".TXT" }));
    try std.testing.expect(hasAnyExtIgnoreCase("01_Goldberg.FLAC", &.{ ".WAV", ".FLAC", ".MP3" }));
    try std.testing.expect(hasAnyExtIgnoreCase("track.wav", &.{ ".WAV", ".FLAC", ".MP3" }));
    try std.testing.expect(hasAnyExtIgnoreCase("SONG.Mp3", &.{ ".WAV", ".FLAC", ".MP3" }));
    try std.testing.expect(!hasAnyExtIgnoreCase("COVER.JPG", &.{ ".WAV", ".FLAC", ".MP3" }));

    const MediaTestComms = struct {
        pub const BusError = error{ IoError, Timeout, NotReady, BufferFull, MediaRemoved, OutOfRange, WriteProtected };
        pub const SdError = error{ CardNotPresent, HotEjectLatched, NotInitialized, WriteProtected, InvalidCsd, OutOfRange, IoFailed };
        pub const Fat32Error = error{ IoFailed, InvalidBootSector, UnsupportedSectorSize, InvalidBpb, BadCluster, ClusterLoopDetected, InvalidPath, NotFound, NotADirectory, IsADirectory };
        pub const AtomicError = Fat32Error || error{ WriteProtected, DiskFull, CrcMismatch, InvalidFileName, DirectoryFull, NotOpen, AlreadyFinalized, Faulted };
        pub const MountOptions = struct { enforce_min_fat32_clusters: bool = true };
        pub const CommitOptions = struct { expected_crc32: ?u32 = null, verify_readback: bool = true };
        pub const CommitReceipt = struct { bytes_written: u32, crc32: u32, first_cluster: u32, replaced_existing: bool };

        pub const BlockIo = struct {
            ptr: *anyopaque,
            isCardInserted: *const fn (*anyopaque) bool,
            isWriteProtected: *const fn (*anyopaque) bool,
            readCidCsd: *const fn (*anyopaque, *[16]u8, *[16]u8) BusError!void,
            readSector: *const fn (*anyopaque, u32, *[SECTOR_SIZE]u8) BusError!void,
            writeSector: *const fn (*anyopaque, u32, *const [SECTOR_SIZE]u8) BusError!void,
            syncHardware: ?*const fn (*anyopaque) BusError!void = null,
        };

        pub const DirEntry = struct {
            name_buf: [128]u8 = @splat(0),
            name_len: u8 = 0,
            is_dir: bool = false,
            first_cluster: u32 = 0,
            file_size: u32 = 0,
            pub fn name(self: *const @This()) []const u8 {
                return self.name_buf[0..self.name_len];
            }
            fn init(nm: []const u8, is_dir: bool, clus: u32, sz: u32) @This() {
                var e: @This() = .{ .is_dir = is_dir, .first_cluster = clus, .file_size = sz };
                @memcpy(e.name_buf[0..nm.len], nm);
                e.name_len = @intCast(nm.len);
                return e;
            }
        };

        pub const Fat32Bpb = struct {
            partition_lba: u32 = 0,
            bytes_per_sector: u16 = 512,
            sectors_per_cluster: u8 = 1,
            reserved_sectors: u16 = 4,
            num_fats: u8 = 2,
            fat_size_sectors: u32 = 2,
            root_cluster: u32 = 2,
            total_sectors: u32 = 128,
            fat_start_lba: u32 = 4,
            data_start_lba: u32 = 8,
            total_clusters: u32 = 120,
            pub fn clusterToLba(self: @This(), clus: u32) Fat32Error!u32 {
                if (clus < 2 or clus - 2 >= self.total_clusters) return Fat32Error.BadCluster;
                return self.data_start_lba + (clus - 2) * self.sectors_per_cluster;
            }
        };

        pub fn SdhiBlockDevice(comptime _: usize) type {
            return struct {
                io: BlockIo,
                pub fn init(io: BlockIo) @This() {
                    return .{ .io = io };
                }
                pub fn mount(_: *@This()) SdError!void {}
                pub fn readSector(self: *@This(), lba: u32, out: *[SECTOR_SIZE]u8) SdError!void {
                    self.io.readSector(self.io.ptr, lba, out) catch return SdError.IoFailed;
                }
                pub fn writeSector(self: *@This(), lba: u32, data: *const [SECTOR_SIZE]u8) SdError!void {
                    self.io.writeSector(self.io.ptr, lba, data) catch return SdError.IoFailed;
                }
                pub fn flushAll(_: *@This()) SdError!usize {
                    return 0;
                }
            };
        }

        pub const Fat32File = struct {
            data: []const u8,
            pos: usize = 0,
            pub fn size(self: *const @This()) u32 {
                return @intCast(self.data.len);
            }
            pub fn read(self: *@This(), out: []u8) Fat32Error!usize {
                const rem = self.data.len - self.pos;
                const take = @min(rem, out.len);
                if (take > 0) {
                    @memcpy(out[0..take], self.data[self.pos .. self.pos + take]);
                    self.pos += take;
                }
                return take;
            }
        };

        pub const Fat32Volume = struct {
            io: BlockIo,
            bpb: Fat32Bpb = .{},
            pub fn mount(io: BlockIo, _: MountOptions) Fat32Error!@This() {
                return .{ .io = io };
            }
            pub fn nextCluster(_: *@This(), _: u32) Fat32Error!?u32 {
                return null;
            }
            pub fn listDir(_: *@This(), dir_clus: u32, out: []DirEntry) Fat32Error![]DirEntry {
                const src: []const DirEntry = switch (dir_clus) {
                    10 => &.{
                        DirEntry.init("Subfolder", true, 11, 0),
                        DirEntry.init("Dune.epub", false, 20, 1024),
                        DirEntry.init("README.MD", false, 21, 128),
                        DirEntry.init("COMIC01.CBZ", false, 22, 4096),
                        DirEntry.init("NOTES.txt", false, 23, 19),
                    },
                    12 => &.{
                        DirEntry.init("COVER.JPG", false, 30, 512),
                        DirEntry.init("01_Bach.FLAC", false, 31, 8192),
                        DirEntry.init("sine440.wav", false, 32, 44),
                        DirEntry.init("PODCAST.Mp3", false, 33, 2048),
                    },
                    else => &.{},
                };
                const n = @min(src.len, out.len);
                @memcpy(out[0..n], src[0..n]);
                return out[0..n];
            }
            pub fn statPath(_: *@This(), path: []const u8) Fat32Error!DirEntry {
                if (std.ascii.eqlIgnoreCase(path, "/BOOKS")) return DirEntry.init("BOOKS", true, 10, 0);
                if (std.ascii.eqlIgnoreCase(path, "/MUSIC")) return DirEntry.init("MUSIC", true, 12, 0);
                if (std.ascii.eqlIgnoreCase(path, "/STATE")) return DirEntry.init("STATE", true, 14, 0);
                return Fat32Error.NotFound;
            }
            pub fn openFile(_: *@This(), path: []const u8) Fat32Error!Fat32File {
                if (std.ascii.eqlIgnoreCase(path, "/BOOKS/NOTES.txt")) {
                    return .{ .data = "Hello from /BOOKS!" };
                }
                return Fat32Error.NotFound;
            }
        };

        pub const fat32_atomic = struct {
            pub fn encodeShortName83(name: []const u8, out: *[11]u8) AtomicError!void {
                @memset(out, ' ');
                const dot = std.mem.indexOfScalar(u8, name, '.');
                const stem = if (dot) |d| name[0..d] else name;
                const ext = if (dot) |d| name[d + 1 ..] else "";
                if (stem.len == 0 or stem.len > 8 or ext.len > 3) return AtomicError.InvalidFileName;
                for (stem, 0..) |c, i| out[i] = std.ascii.toUpper(c);
                for (ext, 0..) |c, i| out[8 + i] = std.ascii.toUpper(c);
            }
            pub fn cleanupOrphanTemps(_: *Fat32Volume, _: []const u8) AtomicError!u32 {
                return 0;
            }
        };

        pub const AtomicFileWriter = struct {
            pub fn begin(_: *Fat32Volume, _: []const u8, _: []const u8, _: u16) AtomicError!@This() {
                return .{};
            }
            pub fn write(_: *@This(), _: []const u8) AtomicError!void {}
            pub fn commit(_: *@This(), _: CommitOptions) AtomicError!CommitReceipt {
                return .{ .bytes_written = 0, .crc32 = 0, .first_cluster = 0, .replaced_existing = false };
            }
            pub fn abort(_: *@This()) void {}
        };
    };

    const MockDisk = struct {
        sectors: [128][SECTOR_SIZE]u8 = @splat(@splat(0)),
        wp: bool = false,
        fn initDisk() @This() {
            var d = @This(){};
            // Populate /STATE cluster 14 (LBA = 8 + 12 = 20) with READER.BIN and RECENT.BIN.
            var dir_sec = &d.sectors[20];
            writeDirEntryBytes(dir_sec[0..32], "READER  BIN", 0x20, 40, 120);
            writeDirEntryBytes(dir_sec[32..64], "RECENT  BIN", 0x20, 41, 492);
            return d;
        }
        fn io(self: *@This()) MediaTestComms.BlockIo {
            return .{
                .ptr = @ptrCast(self),
                .isCardInserted = isIns,
                .isWriteProtected = isWp,
                .readCidCsd = rCidCsd,
                .readSector = rSec,
                .writeSector = wSec,
            };
        }
        fn isIns(_: *anyopaque) bool {
            return true;
        }
        fn isWp(p: *anyopaque) bool {
            return @as(*const @This(), @ptrCast(@alignCast(p))).wp;
        }
        fn rCidCsd(_: *anyopaque, cid: *[16]u8, csd: *[16]u8) MediaTestComms.BusError!void {
            @memset(cid, 0);
            @memset(csd, 0);
        }
        fn rSec(p: *anyopaque, lba: u32, out: *[SECTOR_SIZE]u8) MediaTestComms.BusError!void {
            const s: *@This() = @ptrCast(@alignCast(p));
            out.* = s.sectors[lba];
        }
        fn wSec(p: *anyopaque, lba: u32, data: *const [SECTOR_SIZE]u8) MediaTestComms.BusError!void {
            const s: *@This() = @ptrCast(@alignCast(p));
            if (s.wp) return MediaTestComms.BusError.WriteProtected;
            s.sectors[lba] = data.*;
        }
    };

    var disk = MockDisk.initDisk();
    var svc = SdStorageService(MediaTestComms).init(disk.io());
    try std.testing.expectError(StorageError.NotMounted, svc.wipeStateFiles());
    try svc.mount(.{ .enforce_min_fat32_clusters = false });

    // listBooks filters *.EPUB, *.CBZ, *.TXT case-insensitively and skips dirs/other files.
    var books_buf: [8]MediaEntry = undefined;
    const books = try svc.listBooks(&books_buf);
    try std.testing.expectEqual(@as(usize, 3), books.len);
    try std.testing.expectEqualStrings("Dune.epub", books[0].name());
    try std.testing.expectEqualStrings("COMIC01.CBZ", books[1].name());
    try std.testing.expectEqualStrings("NOTES.txt", books[2].name());

    // listMusic filters *.WAV, *.FLAC, *.MP3 case-insensitively.
    var music_buf: [8]MediaEntry = undefined;
    const music = try svc.listMusic(&music_buf);
    try std.testing.expectEqual(@as(usize, 3), music.len);
    try std.testing.expectEqualStrings("01_Bach.FLAC", music[0].name());
    try std.testing.expectEqualStrings("sine440.wav", music[1].name());
    try std.testing.expectEqualStrings("PODCAST.Mp3", music[2].name());

    // readFileToBuf streams exact bytes and rejects overflow/path traversal cleanly.
    var dst: [32]u8 = undefined;
    const got = try svc.readFileToBuf("/BOOKS", "NOTES.txt", &dst);
    try std.testing.expectEqualStrings("Hello from /BOOKS!", dst[0..got]);
    var tiny: [4]u8 = undefined;
    try std.testing.expectError(StorageError.BufferTooSmall, svc.readFileToBuf("/BOOKS", "NOTES.txt", &tiny));
    try std.testing.expectError(StorageError.InvalidFileName, svc.readFileToBuf("/BOOKS", "../SECRET.TXT", &dst));
    try std.testing.expectError(StorageError.InvalidPath, svc.readFileToBuf("BOOKS", "NOTES.txt", &dst));

    // wipeStateFiles deletes present state files (2 of 3), ignores missing DAP.BIN, then returns 0.
    disk.wp = true;
    try std.testing.expectError(StorageError.WriteProtected, svc.wipeStateFiles());
    disk.wp = false;
    try std.testing.expectEqual(@as(u8, 2), try svc.wipeStateFiles());
    try std.testing.expectEqual(@as(u8, 0), try svc.wipeStateFiles());
}
