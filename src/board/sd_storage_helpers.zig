//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Cohesive FAT32 cluster/FSInfo/directory-entry helpers, PGM codec, and
//! path/size utilities extracted from `src/board/sd_storage.zig`.

const std = @import("std");

pub const SECTOR_SIZE: usize = 512;

pub const fsinfo_lead_sig: u32 = 0x4161_5252;
pub const fsinfo_struct_sig: u32 = 0x6141_7272;
pub const fsinfo_trail_sig: u32 = 0xAA55_0000;
pub const fsinfo_off_struct: usize = 484;
pub const fsinfo_off_free: usize = 488;
pub const fsinfo_off_next: usize = 492;
pub const fsinfo_off_trail: usize = 508;
pub const fsinfo_unknown: u32 = 0xFFFF_FFFF;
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
pub fn normalizeCameraNameExt(req_path: []const u8, ext4: *const [4]u8, out: *[12]u8) []const u8 {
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

pub fn isOrphanTempName(nm: []const u8) bool {
    if (nm.len != 12) return false;
    if (!std.ascii.eqlIgnoreCase(nm[8..12], ".TMP")) return false;
    return std.ascii.eqlIgnoreCase(nm[0..4], "~OPT") or
        std.ascii.eqlIgnoreCase(nm[0..4], "~TMP") or
        std.ascii.eqlIgnoreCase(nm[0..4], "~OLD");
}

pub fn joinPath(dir_path: []const u8, name: []const u8, out: []u8) ?[]const u8 {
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

pub fn writeDirEntryBytes(dst: []u8, short_name: *const [11]u8, attr: u8, first_cluster: u32, file_size: u32) void {
    @memset(dst, 0);
    @memcpy(dst[0..11], short_name);
    dst[11] = attr;
    std.mem.writeInt(u16, dst[20..22], @truncate(first_cluster >> 16), .little);
    std.mem.writeInt(u16, dst[26..28], @truncate(first_cluster & 0xFFFF), .little);
    std.mem.writeInt(u32, dst[28..32], file_size, .little);
}
/// Overflow-safe ceiling division of `bytes` by `cluster_bytes` in `u64`, clamped to `u32`.
pub fn bytesToClustersCeil(bytes: u64, cluster_bytes: u32) u32 {
    if (bytes == 0 or cluster_bytes == 0) return 0;
    const cb: u64 = cluster_bytes;
    return @intCast(@min(((bytes - 1) / cb) +| 1, std.math.maxInt(u32)));
}
pub fn bytesToMibCeil(bytes: u64) u32 {
    if (bytes == 0) return 0;
    return @intCast(@min((bytes + (1024 * 1024) - 1) / (1024 * 1024), std.math.maxInt(u32)));
}
pub fn hasAnyExtIgnoreCase(name: []const u8, exts: []const []const u8) bool {
    for (exts) |ext| {
        if (name.len > ext.len and std.ascii.eqlIgnoreCase(name[name.len - ext.len ..], ext)) return true;
    }
    return false;
}

pub fn FatOps(comptime Comms: type) type {
    return struct {
        const FatVol = Comms.Fat32Volume;

        fn isValidFsInfo(sec: *const [SECTOR_SIZE]u8) bool {
            return std.mem.readInt(u32, sec[0..4], .little) == fsinfo_lead_sig and
                std.mem.readInt(u32, sec[fsinfo_off_struct..][0..4], .little) == fsinfo_struct_sig and
                std.mem.readInt(u32, sec[fsinfo_off_trail..][0..4], .little) == fsinfo_trail_sig;
        }
        pub fn readFsInfoFreeClusters(v: *FatVol) StorageError!?u32 {
            if (v.bpb.reserved_sectors < 2) return null;
            var sec: [SECTOR_SIZE]u8 = undefined;
            v.io.readSector(v.io.ptr, v.bpb.partition_lba + 1, &sec) catch return StorageError.IoFailed;
            if (!isValidFsInfo(&sec)) return null;
            const free_cnt = std.mem.readInt(u32, sec[fsinfo_off_free..][0..4], .little);
            if (free_cnt == fsinfo_unknown or free_cnt > v.bpb.total_clusters) return null;
            return free_cnt;
        }
        pub fn writeFsInfoFreeClusters(v: *FatVol, free_cnt: u32) StorageError!void {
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
        pub fn scanFreeClustersBatched(v: *FatVol) StorageError!u32 {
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
        pub fn createSubdir(v: *FatVol, parent_cluster: u32, short_name: *const [11]u8) StorageError!u32 {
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
        pub fn deleteEntryInDir(v: *FatVol, dir_cluster: u32, short_name: *const [11]u8) StorageError!u32 {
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
                            var back = off;
                            while (back >= 32) {
                                back -= 32;
                                const prev = sec[back .. back + 32];
                                if (prev[0] == 0xE5 or prev[11] != 0x0F) break;
                                prev[0] = 0xE5;
                            }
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
        pub fn freeChain(v: *FatVol, start_cluster: u32) StorageError!u32 {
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
        pub fn mapSdToStorage(err: Comms.SdError) StorageError {
            return switch (err) {
                error.CardNotPresent => error.CardNotPresent,
                error.HotEjectLatched => error.HotEjectLatched,
                error.WriteProtected => error.WriteProtected,
                error.NotInitialized => error.NotMounted,
                error.InvalidCsd, error.OutOfRange, error.IoFailed => error.IoFailed,
            };
        }
        pub fn mapFatToStorage(err: Comms.Fat32Error) StorageError {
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
        pub fn mapAtomicToStorage(err: Comms.AtomicError) StorageError {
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
