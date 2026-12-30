//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap FAT32 random-access range reads (`statFileSize`, `readFileRange`
//! with O(1) sequential cluster cursor cache), batched-FAT random-access temp
//! staging writer (`~OPTxxxx.TMP`), and atomic verified swap (`~OPTxxxx.TMP` ->
//! `<base>.RBOOK` + remove original) for `sd_storage.zig`.

const std = @import("std");
const sd_storage = @import("sd_storage.zig");
const sd_fileops = @import("sd_fileops.zig");
const rbook_format = @import("rbook_format.zig");

const StorageError = sd_storage.StorageError;
const SECTOR_SIZE: usize = sd_storage.SECTOR_SIZE;

/// Tiny 32-byte cursor cache eliminating O(N^2) FAT chain walks on sequential
/// chunked reads (`stream_zip`, `verifyRbook`, `RbookReader`).
pub const RangeReadCache = struct {
    path_hash: u64 = 0,
    file_size: u32 = 0,
    first_cluster: u32 = 0,
    clus_idx: u32 = 0,
    clus: u32 = 0,
    valid: bool = false,

    pub fn invalidate(self: *RangeReadCache) void {
        self.valid = false;
    }

    fn hashPath(path: []const u8) u64 {
        var h: u64 = 0xcbf29ce484222325;
        for (path) |b| {
            h ^= std.ascii.toLower(b);
            h *%= 0x100000001b3;
        }
        return h;
    }
};

pub fn StreamIo(comptime Comms: type) type {
    const FatVol = Comms.Fat32Volume;
    const FileOps = sd_fileops.SdFileOps(Comms);

    return struct {
        /// Returns the exact 32-bit FAT32 file size (up to 4 GiB - 1) of `abs_path`.
        pub fn statFileSize(v: *FatVol, abs_path: []const u8) StorageError!u32 {
            const ent = v.statPath(abs_path) catch |err| return mapFat(err);
            if (ent.is_dir) return StorageError.IsADirectory;
            return ent.file_size;
        }

        /// Random-access cluster-chain seek + bounded read from `abs_path` at `offset`.
        /// Zero heap; safe up to FAT32's 4 GiB - 1 limit with O(1) sequential cursor caching.
        pub noinline fn readFileRangeCached(
            v: *FatVol,
            cache: ?*RangeReadCache,
            abs_path: []const u8,
            offset: u64,
            dst: []u8,
        ) StorageError!usize {
            if (dst.len == 0) return 0;
            const ph = RangeReadCache.hashPath(abs_path);
            var file_size: u32 = undefined;
            var first_cluster: u32 = undefined;
            var hit_cache = false;

            if (cache) |c| {
                if (c.valid and c.path_hash == ph) {
                    file_size = c.file_size;
                    first_cluster = c.first_cluster;
                    hit_cache = true;
                }
            }
            if (!hit_cache) {
                const ent = v.statPath(abs_path) catch |err| return mapFat(err);
                if (ent.is_dir) return StorageError.IsADirectory;
                file_size = ent.file_size;
                first_cluster = ent.first_cluster;
                if (cache) |c| {
                    c.* = .{
                        .path_hash = ph,
                        .file_size = file_size,
                        .first_cluster = first_cluster,
                        .clus_idx = 0,
                        .clus = first_cluster,
                        .valid = true,
                    };
                }
            }

            if (offset >= file_size or first_cluster < 2) return 0;
            const clus_bytes: u64 = @as(u64, v.bpb.sectors_per_cluster) * SECTOR_SIZE;
            if (clus_bytes == 0) return StorageError.InvalidFilesystem;

            const avail: u64 = @as(u64, file_size) - offset;
            const to_read: usize = @intCast(@min(avail, @as(u64, dst.len)));
            const target_clus_u64: u64 = offset / clus_bytes;
            const byte_in_clus: u64 = offset % clus_bytes;
            if (target_clus_u64 >= v.bpb.total_clusters) return 0;
            const target_clus: u32 = @intCast(target_clus_u64);

            var cur_idx: u32 = 0;
            var cur: u32 = first_cluster;
            if (cache) |c| {
                if (c.valid and c.path_hash == ph and c.clus >= 2 and target_clus >= c.clus_idx) {
                    cur_idx = c.clus_idx;
                    cur = c.clus;
                }
            }
            while (cur_idx < target_clus) : (cur_idx += 1) {
                cur = (v.nextCluster(cur) catch |err| return mapFat(err)) orelse return 0;
            }

            var sec_idx: u32 = @intCast(byte_in_clus / SECTOR_SIZE);
            var sec_off: usize = @intCast(byte_in_clus % SECTOR_SIZE);
            var sec: [SECTOR_SIZE]u8 = undefined;
            var copied: usize = 0;
            var clus_steps: u32 = 0;

            while (copied < to_read) {
                const base_lba = v.bpb.clusterToLba(cur) catch return StorageError.BadCluster;
                v.io.readSector(v.io.ptr, base_lba + sec_idx, &sec) catch return StorageError.IoFailed;
                const take = @min(to_read - copied, SECTOR_SIZE - sec_off);
                @memcpy(dst[copied .. copied + take], sec[sec_off .. sec_off + take]);
                copied += take;
                sec_off = 0;
                sec_idx += 1;
                if (copied < to_read and sec_idx >= v.bpb.sectors_per_cluster) {
                    sec_idx = 0;
                    clus_steps += 1;
                    if (clus_steps > v.bpb.total_clusters) return StorageError.BadCluster;
                    cur = (v.nextCluster(cur) catch |err| return mapFat(err)) orelse break;
                    cur_idx += 1;
                }
            }
            if (cache) |c| {
                c.clus_idx = cur_idx;
                c.clus = cur;
            }
            return copied;
        }

        pub fn readFileRange(
            v: *FatVol,
            abs_path: []const u8,
            offset: u64,
            dst: []u8,
        ) StorageError!usize {
            return readFileRangeCached(v, null, abs_path, offset, dst);
        }

        /// Zero-heap random-access FAT32 temp file writer (`~OPTxxxx.TMP`) with
        /// sector-batched FAT allocation for fast multi-MiB `.RBOOK` creation.
        pub const RandomTempWriter = struct {
            vol: *FatVol,
            temp_name_buf: [12]u8 = @splat(0),
            dir_lba: u32 = 0,
            dir_off: u16 = 0,
            first_cluster: u32 = 0,
            last_cluster: u32 = 0,
            alloc_clusters: u32 = 0,
            cached_idx: u32 = 0,
            cached_cluster: u32 = 0,
            alloc_cursor: u32 = 2,
            file_size: u32 = 0,
            active: bool = false,
            last_err: ?StorageError = null,

            pub fn name(self: *const RandomTempWriter) []const u8 {
                return &self.temp_name_buf;
            }

            pub fn begin(v: *FatVol, dir_path: []const u8, seq: u16) StorageError!RandomTempWriter {
                if (v.io.isWriteProtected(v.io.ptr)) return StorageError.WriteProtected;
                const dir_ent = v.statPath(dir_path) catch |err| return mapFat(err);
                if (!dir_ent.is_dir) return StorageError.NotADirectory;

                var w = RandomTempWriter{ .vol = v };
                formatTempName(seq, &w.temp_name_buf);

                FileOps.deleteFile(v, v.io, dir_path, w.name()) catch |err| switch (err) {
                    error.NotFound => {},
                    else => return mapFileOps(err),
                };

                var short_name: [11]u8 = undefined;
                encodeTempShort83(seq, &short_name);
                const loc = try insertZeroFileEntry(v, dir_ent.first_cluster, &short_name);
                w.dir_lba = loc.lba;
                w.dir_off = loc.off;
                w.active = true;
                return w;
            }

            /// Allocates `count` clusters in batches per FAT sector (up to 128 clusters
            /// per FAT sector write instead of 4 FAT writes per cluster!).
            noinline fn extendClustersBatched(self: *RandomTempWriter, need_clus: u32, zero_before_idx: u32) StorageError!void {
                const v = self.vol;
                const max_clus: u64 = @as(u64, v.bpb.total_clusters) + 2;
                var fat_sec_buf: [SECTOR_SIZE]u8 = undefined;
                var pass: u8 = 0;

                while (self.alloc_clusters < need_clus and pass < 2) : (pass += 1) {
                    var start_sec: u32 = @intCast(@min(@as(u64, @max(self.alloc_cursor, 2)) / 128, v.bpb.fat_size_sectors));
                    if (start_sec >= v.bpb.fat_size_sectors) start_sec = 0;
                    const lo: u32 = if (pass == 0) start_sec else 0;
                    const hi: u32 = if (pass == 0) v.bpb.fat_size_sectors else start_sec;

                    var fat_sec: u32 = lo;
                    while (fat_sec < hi and self.alloc_clusters < need_clus) : (fat_sec += 1) {
                        const base_clus: u64 = @as(u64, fat_sec) * 128;
                        if (base_clus >= max_clus) break;
                        v.io.readSector(v.io.ptr, v.bpb.fat_start_lba + fat_sec, &fat_sec_buf) catch
                            return StorageError.IoFailed;

                        var batch_first: u32 = 0;
                        var batch_prev: u32 = 0;
                        var batch_prev_idx: usize = 0;
                        var batch_cnt: u32 = 0;
                        const prev_last = self.last_cluster;
                        const pre_alloc = self.alloc_clusters;

                        for (0..128) |idx| {
                            if (self.alloc_clusters >= need_clus) break;
                            const clus_u64 = base_clus + idx;
                            if (clus_u64 < 2) continue;
                            if (clus_u64 >= max_clus) break;
                            const val = std.mem.readInt(u32, fat_sec_buf[idx * 4 ..][0..4], .little);
                            if ((val & 0x0FFF_FFFF) != 0) continue;

                            const chosen: u32 = @intCast(clus_u64);
                            if (batch_first == 0) {
                                batch_first = chosen;
                            } else {
                                const pval = std.mem.readInt(u32, fat_sec_buf[batch_prev_idx * 4 ..][0..4], .little);
                                std.mem.writeInt(u32, fat_sec_buf[batch_prev_idx * 4 ..][0..4], (pval & 0xF000_0000) | (chosen & 0x0FFF_FFFF), .little);
                            }
                            std.mem.writeInt(u32, fat_sec_buf[idx * 4 ..][0..4], (val & 0xF000_0000) | 0x0FFF_FFFF, .little);
                            batch_prev = chosen;
                            batch_prev_idx = idx;
                            batch_cnt += 1;
                            if (self.alloc_clusters < zero_before_idx) {
                                try zeroCluster(v, chosen);
                            }
                            self.alloc_clusters += 1;
                            self.alloc_cursor = chosen + 1;
                        }

                        if (batch_cnt > 0) {
                            // Write updated FAT sector to all FAT copies once for the whole batch.
                            for (0..v.bpb.num_fats) |copy_idx| {
                                const copy: u8 = @intCast(copy_idx);
                                const lba = v.bpb.fat_start_lba + @as(u32, copy) * v.bpb.fat_size_sectors + fat_sec;
                                v.io.writeSector(v.io.ptr, lba, &fat_sec_buf) catch return StorageError.IoFailed;
                            }
                            if (pre_alloc == 0) {
                                self.first_cluster = batch_first;
                                self.cached_idx = 0;
                                self.cached_cluster = batch_first;
                                // Persist first_cluster to the ~OPTxxxx.TMP directory entry immediately
                                // so power loss or hot-pull mid-write lets cleanupOrphanTemps free the chain.
                                try self.syncDirEntry();
                            } else {
                                try writeFatAll(v, prev_last, batch_first);
                            }
                            self.last_cluster = batch_prev;
                        }
                    }
                }
                if (self.alloc_clusters < need_clus) return StorageError.DiskFull;
            }

            pub noinline fn writeAt(self: *RandomTempWriter, offset: u64, src: []const u8) StorageError!void {
                if (!self.active) return StorageError.IoFailed;
                if (src.len == 0) return;
                const end = std.math.add(u64, offset, src.len) catch return StorageError.InvalidPath;
                if (end > std.math.maxInt(u32)) return StorageError.DiskFull;

                const v = self.vol;
                const clus_bytes: u64 = @as(u64, v.bpb.sectors_per_cluster) * SECTOR_SIZE;
                if (clus_bytes == 0) return StorageError.InvalidFilesystem;

                const need_clus_u64 = (end + clus_bytes - 1) / clus_bytes;
                if (need_clus_u64 > v.bpb.total_clusters) return StorageError.DiskFull;
                const need_clus: u32 = @intCast(need_clus_u64);
                if (self.alloc_clusters < need_clus) {
                    // Zero any sparse gap clusters strictly before `offset`, plus the boundary
                    // cluster at `offset` if writing mid-cluster on a brand-new cluster.
                    const start_clus_idx: u32 = @intCast(offset / clus_bytes);
                    const zero_until: u32 = if ((offset % clus_bytes) != 0) start_clus_idx + 1 else start_clus_idx;
                    try self.extendClustersBatched(need_clus, zero_until);
                }

                var pos: u64 = offset;
                var rem: []const u8 = src;
                var sec: [SECTOR_SIZE]u8 = undefined;

                while (rem.len > 0) {
                    const target_idx: u32 = @intCast(pos / clus_bytes);
                    const clus = try self.clusterAt(target_idx);
                    const byte_in_clus: u64 = pos % clus_bytes;
                    const sec_idx: u32 = @intCast(byte_in_clus / SECTOR_SIZE);
                    const sec_off: usize = @intCast(byte_in_clus % SECTOR_SIZE);
                    const take = @min(rem.len, SECTOR_SIZE - sec_off);
                    const base_lba = v.bpb.clusterToLba(clus) catch return StorageError.BadCluster;
                    const lba = base_lba + sec_idx;

                    if (sec_off == 0 and take == SECTOR_SIZE) {
                        v.io.writeSector(v.io.ptr, lba, rem[0..SECTOR_SIZE]) catch return StorageError.IoFailed;
                    } else {
                        if (pos >= self.file_size and sec_off == 0) {
                            @memset(&sec, 0);
                        } else {
                            v.io.readSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
                        }
                        @memcpy(sec[sec_off .. sec_off + take], rem[0..take]);
                        v.io.writeSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
                    }
                    pos += take;
                    rem = rem[take..];
                }

                if (end > self.file_size) self.file_size = @intCast(end);
            }

            pub fn syncDirEntry(self: *RandomTempWriter) StorageError!void {
                if (!self.active) return StorageError.IoFailed;
                const v = self.vol;
                var sec: [SECTOR_SIZE]u8 = undefined;
                v.io.readSector(v.io.ptr, self.dir_lba, &sec) catch return StorageError.IoFailed;
                const ent = sec[self.dir_off .. self.dir_off + 32];
                std.mem.writeInt(u16, ent[20..22], @truncate(self.first_cluster >> 16), .little);
                std.mem.writeInt(u16, ent[26..28], @truncate(self.first_cluster & 0xFFFF), .little);
                std.mem.writeInt(u32, ent[28..32], self.file_size, .little);
                v.io.writeSector(v.io.ptr, self.dir_lba, &sec) catch return StorageError.IoFailed;
                if (v.io.syncHardware) |sf| sf(v.io.ptr) catch return StorageError.IoFailed;
            }

            pub fn abort(self: *RandomTempWriter) void {
                if (!self.active) return;
                self.active = false;
                const v = self.vol;
                var sec: [SECTOR_SIZE]u8 = undefined;
                if (v.io.readSector(v.io.ptr, self.dir_lba, &sec)) |_| {
                    sec[self.dir_off] = 0xE5;
                    v.io.writeSector(v.io.ptr, self.dir_lba, &sec) catch {};
                } else |_| {}
                if (self.first_cluster >= 2) {
                    freeChain(v, self.first_cluster);
                    self.first_cluster = 0;
                    self.last_cluster = 0;
                    self.alloc_clusters = 0;
                }
                if (v.io.syncHardware) |sf| sf(v.io.ptr) catch {};
            }

            pub fn disarm(self: *RandomTempWriter) void {
                self.active = false;
            }

            pub fn rbookWriteHook(self: *RandomTempWriter) rbook_format.WriteAtHook {
                return .{ .ctx = @ptrCast(self), .write_at_fn = writeHookImpl };
            }

            fn writeHookImpl(ctx: ?*anyopaque, offset: u64, src: []const u8) bool {
                const self: *RandomTempWriter = @ptrCast(@alignCast(ctx orelse return false));
                self.writeAt(offset, src) catch |err| {
                    self.last_err = err;
                    return false;
                };
                return true;
            }

            fn clusterAt(self: *RandomTempWriter, target_idx: u32) StorageError!u32 {
                if (target_idx == 0) return self.first_cluster;
                if (target_idx + 1 == self.alloc_clusters) return self.last_cluster;
                var idx: u32 = undefined;
                var cur: u32 = undefined;
                if (target_idx >= self.cached_idx and self.cached_cluster >= 2) {
                    idx = self.cached_idx;
                    cur = self.cached_cluster;
                } else {
                    idx = 0;
                    cur = self.first_cluster;
                }
                while (idx < target_idx) : (idx += 1) {
                    cur = (self.vol.nextCluster(cur) catch |err| return mapFat(err)) orelse
                        return StorageError.BadCluster;
                }
                self.cached_idx = target_idx;
                self.cached_cluster = cur;
                return cur;
            }
        };

        /// Non-destructively promotes verified `temp_name` (`~OPTxxxx.TMP`) to `target_name`
        /// (`<base>.RBOOK`) using a staging backup rename (`~OLD0000.TMP`) so `DiskFull`
        /// during `renameEntry` NEVER destroys an existing `.rbook`; removes `orig_name`
        /// and any staged backup ONLY after the promotion succeeds and syncs.
        pub noinline fn commitTempSwap(
            v: *FatVol,
            dir_path: []const u8,
            temp_name: []const u8,
            target_name: []const u8,
            orig_name: []const u8,
        ) StorageError!void {
            if (v.io.isWriteProtected(v.io.ptr)) return StorageError.WriteProtected;
            const backup_name = "~OLD0000.TMP";
            const same_target_orig = std.ascii.eqlIgnoreCase(target_name, orig_name);
            var backed_up_target = false;

            // Remove any stale backup from a prior interrupted swap (best effort).
            FileOps.deleteFile(v, v.io, dir_path, backup_name) catch {};

            // Stage existing `target_name` into short 8.3 `backup_name` BEFORE promoting `temp_name`.
            // If this fails (e.g. DiskFull), existing `target_name` remains untouched!
            if (!same_target_orig) {
                if (FileOps.renameEntry(v, v.io, dir_path, target_name, backup_name)) |_| {
                    backed_up_target = true;
                } else |err| switch (err) {
                    error.NotFound => {},
                    else => return mapFileOps(err),
                }
            } else {
                if (FileOps.renameEntry(v, v.io, dir_path, orig_name, backup_name)) |_| {
                    backed_up_target = true;
                } else |err| switch (err) {
                    error.NotFound => {},
                    else => return mapFileOps(err),
                }
            }

            FileOps.renameEntry(v, v.io, dir_path, temp_name, target_name) catch |err| {
                // Roll back staged backup so an existing .rbook is NEVER lost on DiskFull!
                if (backed_up_target) {
                    FileOps.renameEntry(v, v.io, dir_path, backup_name, target_name) catch {};
                    if (v.io.syncHardware) |sf| sf(v.io.ptr) catch {};
                }
                return mapFileOps(err);
            };
            if (v.io.syncHardware) |sf| sf(v.io.ptr) catch return StorageError.IoFailed;

            if (backed_up_target) {
                FileOps.deleteFile(v, v.io, dir_path, backup_name) catch {};
            }
            if (!same_target_orig) {
                FileOps.deleteFile(v, v.io, dir_path, orig_name) catch |err| switch (err) {
                    error.NotFound => {},
                    else => return mapFileOps(err),
                };
            }
            if (v.io.syncHardware) |sf| sf(v.io.ptr) catch return StorageError.IoFailed;
        }

        const DirLoc = struct { lba: u32, off: u16 };

        fn insertZeroFileEntry(v: *FatVol, dir_cluster: u32, short_name: *const [11]u8) StorageError!DirLoc {
            var cur: ?u32 = dir_cluster;
            var last_clus: u32 = dir_cluster;
            var sec: [SECTOR_SIZE]u8 = undefined;
            var steps: u32 = 0;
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
                            writeShortEntry(sec[off .. off + 32], short_name, 0x20, 0, 0);
                            v.io.writeSector(v.io.ptr, lba, &sec) catch return StorageError.IoFailed;
                            return .{ .lba = lba, .off = @intCast(off) };
                        }
                    }
                }
                steps += 1;
                if (steps > v.bpb.total_clusters) return StorageError.DirectoryFull;
                cur = v.nextCluster(clus) catch |err| return mapFat(err);
            }
            const ext = try allocSingleCluster(v);
            try zeroCluster(v, ext);
            try writeFatAll(v, last_clus, ext);
            const ext_lba = v.bpb.clusterToLba(ext) catch return StorageError.BadCluster;
            @memset(&sec, 0);
            writeShortEntry(sec[0..32], short_name, 0x20, 0, 0);
            v.io.writeSector(v.io.ptr, ext_lba, &sec) catch return StorageError.IoFailed;
            return .{ .lba = ext_lba, .off = 0 };
        }

        fn allocSingleCluster(v: *FatVol) StorageError!u32 {
            const max_clus: u64 = @as(u64, v.bpb.total_clusters) + 2;
            var sec_buf: [SECTOR_SIZE]u8 = undefined;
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
                        const chosen: u32 = @intCast(clus);
                        try writeFatAll(v, chosen, 0x0FFF_FFFF);
                        return chosen;
                    }
                }
            }
            return StorageError.DiskFull;
        }

        fn zeroCluster(v: *FatVol, cluster: u32) StorageError!void {
            const base_lba = v.bpb.clusterToLba(cluster) catch return StorageError.BadCluster;
            const zero: [SECTOR_SIZE]u8 = @splat(0);
            for (0..v.bpb.sectors_per_cluster) |s_idx| {
                const s: u32 = @intCast(s_idx);
                v.io.writeSector(v.io.ptr, base_lba + s, &zero) catch return StorageError.IoFailed;
            }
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

        fn freeChain(v: *FatVol, start_cluster: u32) void {
            var freed: u32 = 0;
            var cur: ?u32 = start_cluster;
            while (cur) |clus| {
                if (clus < 2 or clus - 2 >= v.bpb.total_clusters) break;
                const next = v.nextCluster(clus) catch null;
                writeFatAll(v, clus, 0) catch break;
                freed += 1;
                cur = next;
                if (freed > v.bpb.total_clusters) break;
            }
        }

        fn mapFat(err: Comms.Fat32Error) StorageError {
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

        fn mapFileOps(err: sd_fileops.FileOpsError) StorageError {
            return switch (err) {
                error.WriteProtected => error.WriteProtected,
                error.InvalidPath => error.InvalidPath,
                error.InvalidFileName => error.InvalidFileName,
                error.NotFound => error.NotFound,
                error.NotADirectory => error.NotADirectory,
                error.IsADirectory => error.IsADirectory,
                error.DiskFull => error.DiskFull,
                error.DirectoryFull => error.DirectoryFull,
                error.BadCluster => error.BadCluster,
                else => error.IoFailed,
            };
        }
    };
}

fn hexDigit(n: u4) u8 {
    return if (n < 10) '0' + @as(u8, n) else 'A' + @as(u8, n - 10);
}

pub fn formatTempName(seq: u16, out: *[12]u8) void {
    out[0] = '~';
    out[1] = 'O';
    out[2] = 'P';
    out[3] = 'T';
    out[4] = hexDigit(@truncate(seq >> 12));
    out[5] = hexDigit(@truncate(seq >> 8));
    out[6] = hexDigit(@truncate(seq >> 4));
    out[7] = hexDigit(@truncate(seq));
    out[8] = '.';
    out[9] = 'T';
    out[10] = 'M';
    out[11] = 'P';
}

fn encodeTempShort83(seq: u16, out: *[11]u8) void {
    var name12: [12]u8 = undefined;
    formatTempName(seq, &name12);
    @memcpy(out[0..8], name12[0..8]);
    @memcpy(out[8..11], name12[9..12]);
}

fn writeShortEntry(dst: []u8, short_name: *const [11]u8, attr: u8, first_cluster: u32, file_size: u32) void {
    @memset(dst, 0);
    @memcpy(dst[0..11], short_name);
    dst[11] = attr;
    std.mem.writeInt(u16, dst[20..22], @truncate(first_cluster >> 16), .little);
    std.mem.writeInt(u16, dst[26..28], @truncate(first_cluster & 0xFFFF), .little);
    std.mem.writeInt(u32, dst[28..32], file_size, .little);
}

test "sd_stream_io formats valid 8.3 temp names ~OPTxxxx.TMP" {
    var buf: [12]u8 = undefined;
    formatTempName(0x0001, &buf);
    try std.testing.expectEqualStrings("~OPT0001.TMP", &buf);
    formatTempName(0xBEEF, &buf);
    try std.testing.expectEqualStrings("~OPTBEEF.TMP", &buf);
}
