//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap, crash-safe FAT32 directory & file operations over
//! `fw_drv_comms` (`Fat32Volume` + `BlockIo` + `AtomicFileWriter`).
//!
//! Parameterized over `comptime Comms: type` (matching `sd_storage.zig`):
//! - `listDirEntries`: LFN + 8.3 listing, dirs-first deterministic sort
//! - `renameEntry`: 8.3 + LFN-aware rename preserving exact cluster & size
//! - `moveEntry`: crash-safe cross-dir move with `..` repair & cycle check
//! - `createDir`: alloc 1 cluster, zero, write `.`/`..`, link `0x10`, FSInfo
//! - `removeEmptyDir`: non-empty check, delete `0xE5`, free chain, FSInfo
//! - `copyFileAtomic`: streaming `AtomicFileWriter` copy + CRC-32 + LFN support

const std = @import("std");
pub const fat32_names = @import("fat32_names.zig");

pub const SECTOR_SIZE: usize = 512;
pub const max_name_len: usize = fat32_names.max_name_len;

const max_chain_steps: u32 = 16_384;
const max_lfn_slots: usize = fat32_names.max_lfn_slots;
const max_total_slots: usize = max_lfn_slots + 1;
const max_dir_depth: usize = 64;

const fsinfo_lead_sig: u32 = 0x4161_5252;
const fsinfo_struct_sig: u32 = 0x6141_7272;
const fsinfo_trail_sig: u32 = 0xAA55_0000;
const fsinfo_off_struct: usize = 484;
const fsinfo_off_free: usize = 488;
const fsinfo_off_next: usize = 492;
const fsinfo_off_trail: usize = 508;
const fsinfo_unknown: u32 = 0xFFFF_FFFF;

const LfnReader = fat32_names.LfnReader;
const buildLfnEntry = fat32_names.buildLfnEntry;
const lfnChecksum = fat32_names.lfnChecksum;
const decodeShortName = fat32_names.decodeShortName;
const sanitizeFat83 = fat32_names.sanitizeFat83;
const tryEncodeExactUpper83 = fat32_names.tryEncodeExactUpper83;
const isValidFat83Char = fat32_names.isValidFat83Char;
const readEntryCluster = fat32_names.readEntryCluster;
const writeDirEntryBytes = fat32_names.writeDirEntryBytes;
const hasAnyExtIgnoreCase = fat32_names.hasAnyExtIgnoreCase;
const orderName = fat32_names.orderName;

pub const FileOpsError = error{
    IoFailed,
    WriteProtected,
    InvalidPath,
    InvalidFileName,
    NotFound,
    NotADirectory,
    IsADirectory,
    AlreadyExists,
    DirectoryNotEmpty,
    InvalidMove,
    DiskFull,
    DirectoryFull,
    BadCluster,
    ClusterLoopDetected,
    BufferTooSmall,
    CrcMismatch,
};

pub const DirItemKind = enum(u8) { dir, book, audio, image, app_pkg, other };
pub const SortMode = enum(u8) { name, size, kind };

pub const StorageSpace = struct {
    free_bytes: u64 = 0,
    total_bytes: u64 = 0,
};

pub const DirItem = struct {
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    size_bytes: u32 = 0,
    first_cluster: u32 = 0,
    mod_date: u16 = 0,
    mod_time: u16 = 0,
    is_dir: bool = false,
    kind: DirItemKind = .other,

    pub fn name(self: *const DirItem) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Classify a directory entry by directory flag or case-insensitive extension.
pub fn classifyKind(item_name: []const u8, is_dir: bool) DirItemKind {
    if (is_dir) return .dir;
    if (hasAnyExtIgnoreCase(item_name, &.{ ".EPUB", ".CBZ", ".RBOOK", ".TXT", ".PDF", ".DJVU", ".MOBI", ".FB2" })) return .book;
    if (hasAnyExtIgnoreCase(item_name, &.{ ".WAV", ".FLAC", ".MP3", ".OGG", ".OPUS", ".AAC", ".M4A", ".ALAC", ".DSF" })) return .audio;
    if (hasAnyExtIgnoreCase(item_name, &.{ ".PGM", ".PPM", ".BMP", ".PNG", ".JPG", ".JPEG", ".GIF", ".WEBP", ".SVG" })) return .image;
    if (hasAnyExtIgnoreCase(item_name, &.{ ".FWAPP", ".FWA" })) return .app_pkg;
    return .other;
}

/// Strictly validate a single FAT32 directory/file name (8.3 or LFN, 7-bit ASCII).
pub fn validateEntryName(entry_name: []const u8) FileOpsError!void {
    return fat32_names.validateEntryName(entry_name);
}

/// Zero-heap FAT32 file & directory operations parameterized over `fw_drv_comms`.
pub fn SdFileOps(comptime Comms: type) type {
    return struct {
        const FatVol = Comms.Fat32Volume;
        const BlockIo = Comms.BlockIo;
        const AtomicWriter = Comms.AtomicFileWriter;

        const SlotLoc = struct { lba: u32 = 0, offset: u16 = 0 };

        const FoundEntry = struct {
            short_slot: SlotLoc = .{},
            lfn_slots: [max_lfn_slots]SlotLoc = @splat(.{}),
            lfn_count: u8 = 0,
            raw_short: [32]u8 = @splat(0),
            name_buf: [max_name_len]u8 = @splat(0),
            name_len: u8 = 0,
            short_buf: [12]u8 = @splat(0),
            short_len: u8 = 0,
            first_cluster: u32 = 0,
            file_size: u32 = 0,
            mod_date: u16 = 0,
            mod_time: u16 = 0,
            is_dir: bool = false,
            fn name(self: *const @This()) []const u8 {
                return self.name_buf[0..self.name_len];
            }
            fn shortName(self: *const @This()) []const u8 {
                return self.short_buf[0..self.short_len];
            }
        };

        const SlotRun = struct {
            slots: [max_total_slots]SlotLoc = @splat(.{}),
            count: u8 = 0,
            extended_clusters: u32 = 0,
            mark_next_eod: ?SlotLoc = null,
        };

        const DirQuery = union(enum) {
            by_name: []const u8,
            by_short: struct { short: *const [11]u8, exclude: ?SlotLoc },
            dotdot,
            any_live,
        };

        const ClusterWalker = struct {
            cur: ?u32,
            slow: ?u32,
            steps: u32 = 0,
            fn init(start: u32) @This() {
                return .{ .cur = start, .slow = start };
            }
            fn next(self: *@This(), vol: *const FatVol, io: BlockIo) FileOpsError!?u32 {
                const c = self.cur orelse return null;
                self.steps += 1;
                if (self.steps > max_chain_steps) return FileOpsError.ClusterLoopDetected;
                self.cur = try nextClusterChecked(vol, io, c);
                if ((self.steps & 1) == 0) {
                    if (self.slow) |sl| self.slow = try nextClusterChecked(vol, io, sl);
                }
                if (self.cur != null and self.slow != null and self.cur.? == self.slow.?) {
                    return FileOpsError.ClusterLoopDetected;
                }
                return c;
            }
        };

        /// List subdirectories and files in `dir_path`, skipping `.` / `..` /
        /// hidden dot-files / volume labels / deleted entries, sorted with
        /// directories first and then by `sort`.
        pub fn listDirEntries(vol: *FatVol, block_io: BlockIo, dir_path: []const u8, out: []DirItem, sort: SortMode) FileOpsError![]DirItem {
            try bindIo(vol, block_io, false);
            const dir_clus = try resolveDirPath(vol, block_io, dir_path, null);
            const Ctx = struct {
                out: []DirItem,
                count: usize = 0,
                fn onEntry(ctx: *@This(), e: *const FoundEntry) bool {
                    const nm = e.name();
                    if (nm.len == 0 or nm[0] == '.') return true;
                    if (ctx.count < ctx.out.len) {
                        var item = DirItem{
                            .name_len = e.name_len,
                            .size_bytes = if (e.is_dir) 0 else e.file_size,
                            .first_cluster = e.first_cluster,
                            .mod_date = e.mod_date,
                            .mod_time = e.mod_time,
                            .is_dir = e.is_dir,
                            .kind = classifyKind(nm, e.is_dir),
                        };
                        @memcpy(item.name_buf[0..e.name_len], nm);
                        ctx.out[ctx.count] = item;
                        ctx.count += 1;
                    }
                    return true;
                }
            };
            var ctx = Ctx{ .out = out };
            try scanDirLiveEntries(vol, block_io, dir_clus, false, &ctx);
            sortDirItems(out[0..ctx.count], sort);
            return out[0..ctx.count];
        }

        /// Count live non-dot entries in `dir_path` up to `limit` without allocating `DirItem` buffers.
        pub fn countDirEntries(vol: *FatVol, block_io: BlockIo, dir_path: []const u8, limit: u16) FileOpsError!u16 {
            try bindIo(vol, block_io, false);
            const dir_clus = try resolveDirPath(vol, block_io, dir_path, null);
            const Ctx = struct {
                limit: u16,
                count: u16 = 0,
                fn onEntry(ctx: *@This(), e: *const FoundEntry) bool {
                    const nm = e.name();
                    if (nm.len == 0 or nm[0] == '.') return true;
                    if (ctx.count < ctx.limit) ctx.count += 1;
                    return ctx.count < ctx.limit;
                }
            };
            var ctx = Ctx{ .limit = limit };
            try scanDirLiveEntries(vol, block_io, dir_clus, false, &ctx);
            return ctx.count;
        }

        /// Query free and total volume capacity from FSInfo (or a bounded FAT scan fallback).
        pub fn queryStorageSpace(vol: *FatVol, block_io: BlockIo) FileOpsError!StorageSpace {
            try bindIo(vol, block_io, false);
            const clus_bytes: u64 = @as(u64, vol.bpb.sectors_per_cluster) * @as(u64, SECTOR_SIZE);
            const total_bytes: u64 = @as(u64, vol.bpb.total_clusters) * clus_bytes;
            if (vol.bpb.reserved_sectors >= 2) {
                var sec: [SECTOR_SIZE]u8 = undefined;
                try readSector(block_io, vol.bpb.partition_lba + 1, &sec);
                if (std.mem.readInt(u32, sec[0..4], .little) == fsinfo_lead_sig and
                    std.mem.readInt(u32, sec[fsinfo_off_struct..][0..4], .little) == fsinfo_struct_sig and
                    std.mem.readInt(u32, sec[fsinfo_off_trail..][0..4], .little) == fsinfo_trail_sig)
                {
                    const cur_free = std.mem.readInt(u32, sec[fsinfo_off_free..][0..4], .little);
                    if (cur_free != fsinfo_unknown and cur_free <= vol.bpb.total_clusters) {
                        return .{ .free_bytes = @as(u64, cur_free) * clus_bytes, .total_bytes = total_bytes };
                    }
                }
            }
            const scan_secs = @min(vol.bpb.fat_size_sectors, @as(u32, 512));
            var free_clus: u32 = 0;
            var sec: [SECTOR_SIZE]u8 = undefined;
            for (0..scan_secs) |s_idx| {
                const s: u32 = @intCast(s_idx);
                try readSector(block_io, vol.bpb.fat_start_lba + s, &sec);
                const start_e: usize = if (s == 0) 2 else 0;
                for (start_e..SECTOR_SIZE / 4) |e| {
                    const clus = s * (SECTOR_SIZE / 4) + @as(u32, @intCast(e));
                    if (clus - 2 >= vol.bpb.total_clusters) break;
                    if ((std.mem.readInt(u32, sec[e * 4 ..][0..4], .little) & 0x0FFF_FFFF) == 0) free_clus += 1;
                }
            }
            return .{ .free_bytes = @as(u64, @min(free_clus, vol.bpb.total_clusters)) * clus_bytes, .total_bytes = total_bytes };
        }

        /// Rename an entry inside `dir_path` (8.3 or LFN), preserving exact
        /// `first_cluster` and `file_size`, rejecting collisions and bad names.
        pub fn renameEntry(vol: *FatVol, block_io: BlockIo, dir_path: []const u8, old_name: []const u8, new_name: []const u8) FileOpsError!void {
            try bindIo(vol, block_io, true);
            try validateEntryName(old_name);
            try validateEntryName(new_name);
            const dir_clus = try resolveDirPath(vol, block_io, dir_path, null);
            const found = (try findInDir(vol, block_io, dir_clus, .{ .by_name = old_name })) orelse return FileOpsError.NotFound;

            if (try findInDir(vol, block_io, dir_clus, .{ .by_name = new_name })) |coll| {
                const same_slot = coll.short_slot.lba == found.short_slot.lba and coll.short_slot.offset == found.short_slot.offset;
                if (!same_slot or std.mem.eql(u8, found.name(), new_name)) return FileOpsError.AlreadyExists;
            }

            var new_short: [11]u8 = undefined;
            const need_lfn = try prepareShortName(vol, block_io, dir_clus, new_name, found.short_slot, &new_short);
            var new_raw = found.raw_short;
            @memcpy(new_raw[0..11], &new_short);

            if (!need_lfn and found.lfn_count == 0) {
                try writeRawSlot(block_io, found.short_slot, &new_raw);
                try syncDevice(block_io);
                return;
            }

            const ext_clus = try writeNamedEntry(vol, block_io, dir_clus, new_name, &new_short, &new_raw, need_lfn);
            try syncDevice(block_io);
            try deleteFoundSlots(block_io, &found);
            if (ext_clus > 0) try adjustFsInfoFreeCount(vol, block_io, -@as(i64, ext_clus), null);
            try syncDevice(block_io);
        }

        /// Crash-safe cross-directory move preserving exact cluster chain:
        /// writes entry in `dst_dir` FIRST, flushes, updates `..` for moved
        /// subdirectories, THEN deletes the source entry in `src_dir`.
        pub fn moveEntry(vol: *FatVol, block_io: BlockIo, src_dir: []const u8, name: []const u8, dst_dir: []const u8) FileOpsError!void {
            try bindIo(vol, block_io, true);
            try validateEntryName(name);
            const src_clus = try resolveDirPath(vol, block_io, src_dir, null);
            const found = (try findInDir(vol, block_io, src_clus, .{ .by_name = name })) orelse return FileOpsError.NotFound;

            var ancestors: [max_dir_depth]u32 = @splat(0);
            var anc_count: usize = 0;
            const dst_clus = try resolveDirPath(vol, block_io, dst_dir, .{ .buf = &ancestors, .count = &anc_count });

            if (found.is_dir) {
                if (found.first_cluster == dst_clus) return FileOpsError.InvalidMove;
                for (ancestors[0..anc_count]) |anc| {
                    if (anc == found.first_cluster) return FileOpsError.InvalidMove;
                }
                if (try isClusterAncestorViaDotDot(vol, block_io, dst_clus, found.first_cluster)) return FileOpsError.InvalidMove;
            }
            if (try findInDir(vol, block_io, dst_clus, .{ .by_name = found.name() }) != null) return FileOpsError.AlreadyExists;

            var dst_short: [11]u8 = undefined;
            const need_lfn = try prepareShortName(vol, block_io, dst_clus, found.name(), null, &dst_short);
            var dst_raw = found.raw_short;
            @memcpy(dst_raw[0..11], &dst_short);

            const ext_clus = try writeNamedEntry(vol, block_io, dst_clus, found.name(), &dst_short, &dst_raw, need_lfn);
            try syncDevice(block_io);

            if (found.is_dir and found.first_cluster >= 2) {
                try updateDotDotPointer(vol, block_io, found.first_cluster, if (dst_clus == vol.bpb.root_cluster) 0 else dst_clus);
                try syncDevice(block_io);
            }

            try deleteFoundSlots(block_io, &found);
            if (ext_clus > 0) try adjustFsInfoFreeCount(vol, block_io, -@as(i64, ext_clus), null);
            try syncDevice(block_io);
        }

        /// Create a subdirectory in `parent_dir`: allocates 1 cluster, zeroes it,
        /// writes `.` and `..`, links the `0x10` entry in `parent_dir`, and updates FSInfo.
        pub fn createDir(vol: *FatVol, block_io: BlockIo, parent_dir: []const u8, name: []const u8) FileOpsError!void {
            try bindIo(vol, block_io, true);
            try validateEntryName(name);
            const parent_clus = try resolveDirPath(vol, block_io, parent_dir, null);
            if (try findInDir(vol, block_io, parent_clus, .{ .by_name = name }) != null) return FileOpsError.AlreadyExists;

            var short_name: [11]u8 = undefined;
            const need_lfn = try prepareShortName(vol, block_io, parent_clus, name, null, &short_name);

            const new_clus = try allocCluster(vol, block_io);
            errdefer _ = freeChain(vol, block_io, new_clus) catch {};

            const base_lba = try clusterToLba(vol, new_clus);
            var sec: [SECTOR_SIZE]u8 = @splat(0);
            writeDirEntryBytes(sec[0..32], ".          ", 0x10, new_clus, 0);
            writeDirEntryBytes(sec[32..64], "..         ", 0x10, if (parent_clus == vol.bpb.root_cluster) 0 else parent_clus, 0);
            try writeSector(block_io, base_lba, &sec);
            const zero: [SECTOR_SIZE]u8 = @splat(0);
            var s: u32 = 1;
            while (s < vol.bpb.sectors_per_cluster) : (s += 1) try writeSector(block_io, base_lba + s, &zero);
            try syncDevice(block_io);

            var raw_ent: [32]u8 = undefined;
            writeDirEntryBytes(&raw_ent, &short_name, 0x10, new_clus, 0);
            const ext_clus = try writeNamedEntry(vol, block_io, parent_clus, name, &short_name, &raw_ent, need_lfn);

            try adjustFsInfoFreeCount(vol, block_io, -(1 + @as(i64, ext_clus)), new_clus + 1);
            try syncDevice(block_io);
        }

        /// Remove an empty subdirectory: refuses with `error.DirectoryNotEmpty`
        /// if any live entry besides `.` and `..` exists; otherwise deletes the
        /// entry, frees its cluster chain, and updates FSInfo.
        pub fn removeEmptyDir(vol: *FatVol, block_io: BlockIo, parent_dir: []const u8, name: []const u8) FileOpsError!void {
            try bindIo(vol, block_io, true);
            try validateEntryName(name);
            const parent_clus = try resolveDirPath(vol, block_io, parent_dir, null);
            const found = (try findInDir(vol, block_io, parent_clus, .{ .by_name = name })) orelse return FileOpsError.NotFound;

            if (!found.is_dir) return FileOpsError.NotADirectory;
            if (found.first_cluster == vol.bpb.root_cluster) return FileOpsError.InvalidPath;
            if (found.first_cluster >= 2 and (try findInDir(vol, block_io, found.first_cluster, .any_live)) != null) {
                return FileOpsError.DirectoryNotEmpty;
            }

            try deleteFoundSlots(block_io, &found);
            try syncDevice(block_io);

            const freed = if (found.first_cluster >= 2) try freeChain(vol, block_io, found.first_cluster) else 0;
            if (freed > 0) try adjustFsInfoFreeCount(vol, block_io, @as(i64, freed), found.first_cluster);
            try syncDevice(block_io);
        }

        /// Recursively remove a directory and all nested files/subdirectories (bounded depth,
        /// zero heap, zero recursion stack growth), freeing all FAT chains and updating FSInfo.
        pub noinline fn removeDirRecursive(vol: *FatVol, block_io: BlockIo, parent_dir: []const u8, name: []const u8) FileOpsError!void {
            try bindIo(vol, block_io, true);
            try validateEntryName(name);
            const parent_clus = try resolveDirPath(vol, block_io, parent_dir, null);
            const target = (try findInDir(vol, block_io, parent_clus, .{ .by_name = name })) orelse return FileOpsError.NotFound;
            if (!target.is_dir) return FileOpsError.NotADirectory;
            if (target.first_cluster == vol.bpb.root_cluster) return FileOpsError.InvalidPath;

            var total_freed: u32 = 0;
            var stack: [max_dir_depth]u32 = @splat(0);
            var depth: usize = 0;
            if (target.first_cluster >= 2) {
                stack[0] = target.first_cluster;
                depth = 1;
            }
            var guard: u32 = 0;
            while (depth > 0) {
                guard += 1;
                if (guard > 16_384) return FileOpsError.IoFailed;
                const cur_clus = stack[depth - 1];
                if (try findInDir(vol, block_io, cur_clus, .any_live)) |child| {
                    if (child.is_dir and child.first_cluster >= 2) {
                        if (try findInDir(vol, block_io, child.first_cluster, .any_live)) |_| {
                            if (depth >= max_dir_depth) return FileOpsError.DirectoryNotEmpty;
                            stack[depth] = child.first_cluster;
                            depth += 1;
                            continue;
                        }
                    }
                    try deleteFoundSlots(block_io, &child);
                    if (child.first_cluster >= 2) {
                        total_freed +|= try freeChain(vol, block_io, child.first_cluster);
                    }
                } else {
                    depth -= 1;
                }
            }

            try deleteFoundSlots(block_io, &target);
            try syncDevice(block_io);
            if (target.first_cluster >= 2) {
                total_freed +|= try freeChain(vol, block_io, target.first_cluster);
            }
            if (total_freed > 0) try adjustFsInfoFreeCount(vol, block_io, @as(i64, total_freed), target.first_cluster);
            try syncDevice(block_io);
        }

        /// Remove a regular file (8.3 or LFN), reclaim its cluster chain, and update FSInfo.
        pub fn deleteFile(vol: *FatVol, block_io: BlockIo, parent_dir: []const u8, name: []const u8) FileOpsError!void {
            try bindIo(vol, block_io, true);
            try validateEntryName(name);
            const parent_clus = try resolveDirPath(vol, block_io, parent_dir, null);
            const found = (try findInDir(vol, block_io, parent_clus, .{ .by_name = name })) orelse return FileOpsError.NotFound;
            if (found.is_dir) return FileOpsError.IsADirectory;
            try deleteFoundSlots(block_io, &found);
            try syncDevice(block_io);
            const freed = if (found.first_cluster >= 2) try freeChain(vol, block_io, found.first_cluster) else 0;
            if (freed > 0) try adjustFsInfoFreeCount(vol, block_io, @as(i64, freed), found.first_cluster);
            try syncDevice(block_io);
        }

        /// Stream-copy `src_dir/src_name` to `dst_dir/dst_name` via `AtomicFileWriter`
        /// (staging temp + read-back CRC-32 verify + atomic rename), supporting both
        /// 8.3 and LFN names such as `.fwapp` packages in `/APPS/INSTALLED/`.
        pub fn copyFileAtomic(vol: *FatVol, block_io: BlockIo, src_dir: []const u8, src_name: []const u8, dst_dir: []const u8, dst_name: []const u8, scratch: []u8) FileOpsError!void {
            try bindIo(vol, block_io, true);
            if (scratch.len == 0) return FileOpsError.BufferTooSmall;
            try validateEntryName(src_name);
            try validateEntryName(dst_name);

            const src_dir_clus = try resolveDirPath(vol, block_io, src_dir, null);
            const dst_dir_clus = try resolveDirPath(vol, block_io, dst_dir, null);
            const src_entry = (try findInDir(vol, block_io, src_dir_clus, .{ .by_name = src_name })) orelse return FileOpsError.NotFound;
            if (src_entry.is_dir) return FileOpsError.IsADirectory;

            const existing_dst = try findInDir(vol, block_io, dst_dir_clus, .{ .by_name = dst_name });
            if (existing_dst) |ex| {
                if (ex.is_dir) return FileOpsError.IsADirectory;
            }
            var old_dst_clus: u32 = 0;
            if (existing_dst) |ex| {
                if (ex.first_cluster >= 2) {
                    var w = ClusterWalker.init(ex.first_cluster);
                    while (try w.next(vol, block_io)) |_| old_dst_clus += 1;
                }
            }

            var dst_short: [11]u8 = undefined;
            const need_lfn = !tryEncodeExactUpper83(dst_name, &dst_short);
            const use_staged_lfn = need_lfn or (existing_dst != null and existing_dst.?.lfn_count > 0);
            var stage_name_buf: [12]u8 = undefined;
            const atomic_target: []const u8 = if (!use_staged_lfn) dst_name else try pickUnusedStageName83(vol, block_io, dst_dir_clus, &stage_name_buf);

            var seq_h: u32 = src_entry.first_cluster ^ 0x5A3C;
            for (dst_name) |b| seq_h = (seq_h *% 33) ^ b;
            const seq_u16: u16 = @truncate(seq_h);
            vol.io = block_io;
            var writer = AtomicWriter.begin(vol, dst_dir, atomic_target, if (seq_u16 == 0) 1 else seq_u16) catch |err| return mapAtomicError(err);
            errdefer writer.abort();

            var crc = std.hash.Crc32.init();
            try streamClusterChainToWriter(vol, block_io, src_entry.first_cluster, src_entry.file_size, scratch, &writer, &crc);
            const receipt = writer.commit(.{ .expected_crc32 = crc.final(), .verify_readback = true }) catch |err| return mapAtomicError(err);

            var dir_ext_clus: u32 = 0;
            var freed_old_clus: u32 = 0;
            if (!use_staged_lfn) {
                if (receipt.replaced_existing) freed_old_clus = old_dst_clus;
            } else {
                const staged_found = (try findInDir(vol, block_io, dst_dir_clus, .{ .by_name = atomic_target })) orelse return FileOpsError.IoFailed;
                var staged_active = true;
                var final_linked = false;
                errdefer if (staged_active) {
                    deleteFoundSlots(block_io, &staged_found) catch {};
                    if (!final_linked and receipt.first_cluster >= 2) _ = freeChain(vol, block_io, receipt.first_cluster) catch {};
                    syncDevice(block_io) catch {};
                };
                if (need_lfn) {
                    try makeUniqueShortAlias(vol, block_io, dst_dir_clus, dst_name, if (existing_dst) |ex| ex.short_slot else null, &dst_short);
                }
                var final_raw: [32]u8 = undefined;
                writeDirEntryBytes(&final_raw, &dst_short, 0x20, receipt.first_cluster, receipt.bytes_written);
                dir_ext_clus = try writeNamedEntry(vol, block_io, dst_dir_clus, dst_name, &dst_short, &final_raw, need_lfn);
                final_linked = true;
                try syncDevice(block_io);
                try deleteFoundSlots(block_io, &staged_found);
                staged_active = false;
                if (existing_dst) |ex| try deleteFoundSlots(block_io, &ex);
                try syncDevice(block_io);
                if (existing_dst) |ex| {
                    if (ex.first_cluster >= 2 and ex.first_cluster != receipt.first_cluster) {
                        freed_old_clus = try freeChain(vol, block_io, ex.first_cluster);
                    }
                }
            }

            const clus_bytes: u64 = @as(u64, vol.bpb.sectors_per_cluster) * @as(u64, SECTOR_SIZE);
            const new_clus: u32 = if (receipt.bytes_written == 0 or clus_bytes == 0)
                0
            else
                @intCast(@min(((@as(u64, receipt.bytes_written) - 1) / clus_bytes) +| 1, std.math.maxInt(u32)));
            const delta: i64 = @as(i64, freed_old_clus) - @as(i64, new_clus) - @as(i64, dir_ext_clus);
            if (delta != 0) try adjustFsInfoFreeCount(vol, block_io, delta, null);
            try syncDevice(block_io);
        }

        const AncestorTrack = struct { buf: []u32, count: *usize };

        fn bindIo(vol: *FatVol, block_io: BlockIo, writable: bool) FileOpsError!void {
            vol.io = block_io;
            if (!block_io.isCardInserted(block_io.ptr)) return FileOpsError.IoFailed;
            if (writable and block_io.isWriteProtected(block_io.ptr)) return FileOpsError.WriteProtected;
        }
        fn readSector(block_io: BlockIo, lba: u32, out: *[SECTOR_SIZE]u8) FileOpsError!void {
            block_io.readSector(block_io.ptr, lba, out) catch return FileOpsError.IoFailed;
        }
        fn writeSector(block_io: BlockIo, lba: u32, data: *const [SECTOR_SIZE]u8) FileOpsError!void {
            block_io.writeSector(block_io.ptr, lba, data) catch return FileOpsError.IoFailed;
        }
        fn syncDevice(block_io: BlockIo) FileOpsError!void {
            if (block_io.syncHardware) |f| f(block_io.ptr) catch return FileOpsError.IoFailed;
        }
        fn clusterToLba(vol: *const FatVol, clus: u32) FileOpsError!u32 {
            if (clus < 2 or clus - 2 >= vol.bpb.total_clusters) return FileOpsError.BadCluster;
            const off = std.math.mul(u32, clus - 2, @as(u32, vol.bpb.sectors_per_cluster)) catch return FileOpsError.BadCluster;
            return std.math.add(u32, vol.bpb.data_start_lba, off) catch FileOpsError.BadCluster;
        }
        fn nextClusterChecked(vol: *const FatVol, block_io: BlockIo, clus: u32) FileOpsError!?u32 {
            if (clus < 2 or clus - 2 >= vol.bpb.total_clusters) return FileOpsError.BadCluster;
            const byte_off: u64 = @as(u64, clus) * 4;
            const sec_off: u32 = @intCast(byte_off / SECTOR_SIZE);
            if (sec_off >= vol.bpb.fat_size_sectors) return FileOpsError.BadCluster;
            var sec: [SECTOR_SIZE]u8 = undefined;
            try readSector(block_io, std.math.add(u32, vol.bpb.fat_start_lba, sec_off) catch return FileOpsError.BadCluster, &sec);
            const raw = std.mem.readInt(u32, sec[@intCast(byte_off % SECTOR_SIZE)..][0..4], .little) & 0x0FFF_FFFF;
            if (raw >= 0x0FFF_FFF8) return null;
            if (raw < 2 or raw == 0x0FFF_FFF7 or raw - 2 >= vol.bpb.total_clusters) return FileOpsError.BadCluster;
            return raw;
        }

        fn scanDirLiveEntries(vol: *const FatVol, block_io: BlockIo, dir_clus: u32, include_dots: bool, ctx: anytype) FileOpsError!void {
            var lfn = LfnReader{};
            var lfn_slots: [max_lfn_slots]SlotLoc = @splat(.{});
            var lfn_slot_cnt: u8 = 0;
            var sec: [SECTOR_SIZE]u8 = undefined;
            var walk = ClusterWalker.init(dir_clus);
            while (try walk.next(vol, block_io)) |clus| {
                const base_lba = try clusterToLba(vol, clus);
                for (0..vol.bpb.sectors_per_cluster) |s_idx| {
                    const s: u32 = @intCast(s_idx);
                    const lba = base_lba + s;
                    try readSector(block_io, lba, &sec);
                    var off: usize = 0;
                    while (off < SECTOR_SIZE) : (off += 32) {
                        const ent = sec[off .. off + 32];
                        if (ent[0] == 0x00) return;
                        if (ent[0] == 0xE5 or (ent[11] != 0x0F and (ent[11] & 0x08) != 0)) {
                            lfn.reset();
                            lfn_slot_cnt = 0;
                            continue;
                        }
                        if (ent[11] == 0x0F) {
                            if ((ent[0] & 0x40) != 0) lfn_slot_cnt = 0;
                            lfn.feed(ent);
                            if (lfn.active and lfn_slot_cnt < max_lfn_slots) {
                                lfn_slots[lfn_slot_cnt] = .{ .lba = lba, .offset = @intCast(off) };
                                lfn_slot_cnt += 1;
                            } else lfn_slot_cnt = 0;
                            continue;
                        }
                        var entry = FoundEntry{
                            .short_slot = .{ .lba = lba, .offset = @intCast(off) },
                            .first_cluster = readEntryCluster(ent),
                            .file_size = std.mem.readInt(u32, ent[28..32], .little),
                            .mod_time = std.mem.readInt(u16, ent[22..24], .little),
                            .mod_date = std.mem.readInt(u16, ent[24..26], .little),
                            .is_dir = (ent[11] & 0x10) != 0,
                        };
                        @memcpy(&entry.raw_short, ent);
                        entry.short_len = decodeShortName(ent[0..11], &entry.short_buf);
                        if (lfn.finalize(lfnChecksum(ent[0..11]), &entry.name_buf)) |nlen| {
                            entry.name_len = nlen;
                            entry.lfn_count = lfn_slot_cnt;
                            if (lfn_slot_cnt > 0) @memcpy(entry.lfn_slots[0..lfn_slot_cnt], lfn_slots[0..lfn_slot_cnt]);
                        } else {
                            entry.name_len = entry.short_len;
                            @memcpy(entry.name_buf[0..entry.short_len], entry.short_buf[0..entry.short_len]);
                        }
                        lfn.reset();
                        lfn_slot_cnt = 0;
                        if (!include_dots and (std.mem.eql(u8, ent[0..11], ".          ") or std.mem.eql(u8, ent[0..11], "..         "))) continue;
                        if (!ctx.onEntry(&entry)) return;
                    }
                }
            }
        }

        fn findInDir(vol: *const FatVol, block_io: BlockIo, dir_clus: u32, query: DirQuery) FileOpsError!?FoundEntry {
            const Ctx = struct {
                q: DirQuery,
                hit: ?FoundEntry = null,
                fn onEntry(ctx: *@This(), e: *const FoundEntry) bool {
                    const matched = switch (ctx.q) {
                        .by_name => |t| std.ascii.eqlIgnoreCase(e.name(), t) or std.ascii.eqlIgnoreCase(e.shortName(), t),
                        .by_short => |s| blk: {
                            if (s.exclude) |ex| if (ex.lba == e.short_slot.lba and ex.offset == e.short_slot.offset) break :blk false;
                            break :blk std.mem.eql(u8, e.raw_short[0..11], s.short);
                        },
                        .dotdot => e.is_dir and std.mem.eql(u8, e.raw_short[0..11], "..         "),
                        .any_live => true,
                    };
                    if (matched) {
                        ctx.hit = e.*;
                        return false;
                    }
                    return true;
                }
            };
            var ctx = Ctx{ .q = query };
            const inc_dots = query == .by_short or query == .dotdot;
            try scanDirLiveEntries(vol, block_io, dir_clus, inc_dots, &ctx);
            return ctx.hit;
        }

        fn pushAncestor(ancestors: ?AncestorTrack, clus: u32) void {
            if (ancestors) |tr| if (tr.count.* < tr.buf.len) {
                tr.buf[tr.count.*] = clus;
                tr.count.* += 1;
            };
        }
        fn resolveDirPath(vol: *const FatVol, block_io: BlockIo, abs_path: []const u8, ancestors: ?AncestorTrack) FileOpsError!u32 {
            if (abs_path.len == 0 or abs_path[0] != '/' or std.mem.indexOfScalar(u8, abs_path, '\\') != null) return FileOpsError.InvalidPath;
            var cur_clus = vol.bpb.root_cluster;
            pushAncestor(ancestors, cur_clus);
            var it = std.mem.splitScalar(u8, abs_path[1..], '/');
            while (it.next()) |seg| {
                if (seg.len == 0) continue;
                if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return FileOpsError.InvalidPath;
                const hit = (try findInDir(vol, block_io, cur_clus, .{ .by_name = seg })) orelse return FileOpsError.NotFound;
                if (!hit.is_dir) return FileOpsError.NotADirectory;
                cur_clus = hit.first_cluster;
                pushAncestor(ancestors, cur_clus);
            }
            return cur_clus;
        }

        fn prepareShortName(vol: *const FatVol, block_io: BlockIo, dir_clus: u32, name: []const u8, exclude: ?SlotLoc, out: *[11]u8) FileOpsError!bool {
            if (tryEncodeExactUpper83(name, out)) return false;
            try makeUniqueShortAlias(vol, block_io, dir_clus, name, exclude, out);
            return true;
        }

        fn makeUniqueShortAlias(vol: *const FatVol, block_io: BlockIo, dir_clus: u32, long_name: []const u8, exclude: ?SlotLoc, out: *[11]u8) FileOpsError!void {
            const dot = std.mem.lastIndexOfScalar(u8, long_name, '.');
            const raw_stem = if (dot) |d| (if (d > 0) long_name[0..d] else long_name) else long_name;
            const raw_ext = if (dot) |d| (if (d > 0) long_name[d + 1 ..] else "") else "";
            var stem_clean: [8]u8 = @splat(' ');
            var stem_len = sanitizeFat83(raw_stem, &stem_clean);
            if (stem_len == 0) {
                @memcpy(stem_clean[0..4], "FILE");
                stem_len = 4;
            }
            var ext_clean: [3]u8 = @splat(' ');
            _ = sanitizeFat83(raw_ext, &ext_clean);
            var n: u32 = 1;
            while (n <= 9999) : (n += 1) {
                var num_buf: [8]u8 = undefined;
                const suffix = std.fmt.bufPrint(&num_buf, "~{d}", .{n}) catch unreachable;
                const keep = @min(stem_len, 8 - suffix.len);
                @memset(out, ' ');
                @memcpy(out[0..keep], stem_clean[0..keep]);
                @memcpy(out[keep .. keep + suffix.len], suffix);
                @memcpy(out[8..11], &ext_clean);
                if ((try findInDir(vol, block_io, dir_clus, .{ .by_short = .{ .short = out, .exclude = exclude } })) == null) return;
            }
            return FileOpsError.DirectoryFull;
        }

        fn allocateContiguousDirSlots(vol: *const FatVol, block_io: BlockIo, dir_clus: u32, needed: u8) FileOpsError!SlotRun {
            if (needed == 0 or needed > max_total_slots) return FileOpsError.InvalidFileName;
            var run = SlotRun{};
            var sec: [SECTOR_SIZE]u8 = undefined;
            var walk = ClusterWalker.init(dir_clus);
            var last_clus: u32 = dir_clus;
            var seen_eod = false;
            while (try walk.next(vol, block_io)) |clus| {
                last_clus = clus;
                const base_lba = try clusterToLba(vol, clus);
                for (0..vol.bpb.sectors_per_cluster) |s_idx| {
                    const s: u32 = @intCast(s_idx);
                    const lba = base_lba + s;
                    try readSector(block_io, lba, &sec);
                    var off: usize = 0;
                    while (off < SECTOR_SIZE) : (off += 32) {
                        if (sec[off] == 0x00) seen_eod = true;
                        if (seen_eod or sec[off] == 0xE5) {
                            run.slots[run.count] = .{ .lba = lba, .offset = @intCast(off) };
                            run.count += 1;
                            if (run.count == needed) {
                                if (seen_eod) {
                                    if (off + 32 < SECTOR_SIZE) {
                                        run.mark_next_eod = .{ .lba = lba, .offset = @intCast(off + 32) };
                                    } else if (s + 1 < vol.bpb.sectors_per_cluster) {
                                        run.mark_next_eod = .{ .lba = lba + 1, .offset = 0 };
                                    }
                                }
                                return run;
                            }
                        } else run.count = 0;
                    }
                }
                if (seen_eod) break;
            }
            const ext_clus = try allocCluster(vol, block_io);
            errdefer _ = freeChain(vol, block_io, ext_clus) catch {};
            const ext_lba = try clusterToLba(vol, ext_clus);
            const zero: [SECTOR_SIZE]u8 = @splat(0);
            var zs: u32 = 0;
            while (zs < vol.bpb.sectors_per_cluster) : (zs += 1) try writeSector(block_io, ext_lba + zs, &zero);
            try writeFatAll(vol, block_io, last_clus, ext_clus);
            run.extended_clusters = 1;
            var rem_off: usize = 0;
            while (run.count < needed and rem_off < SECTOR_SIZE) : (rem_off += 32) {
                run.slots[run.count] = .{ .lba = ext_lba, .offset = @intCast(rem_off) };
                run.count += 1;
            }
            if (run.count < needed) return FileOpsError.DirectoryFull;
            return run;
        }

        fn writeNamedEntry(vol: *const FatVol, block_io: BlockIo, dir_clus: u32, entry_name: []const u8, short_11: *const [11]u8, raw_short: *const [32]u8, need_lfn: bool) FileOpsError!u32 {
            const lfn_cnt: u8 = if (need_lfn) fat32_names.lfnSlotCount(entry_name) else 0;
            const run = try allocateContiguousDirSlots(vol, block_io, dir_clus, lfn_cnt + 1);
            if (run.mark_next_eod) |eod_slot| {
                const zero_ent: [32]u8 = @splat(0);
                try writeRawSlot(block_io, eod_slot, &zero_ent);
            }
            if (need_lfn) {
                const csum = lfnChecksum(short_11);
                var idx: u8 = 0;
                while (idx < lfn_cnt) : (idx += 1) {
                    var lfn_raw: [32]u8 = undefined;
                    buildLfnEntry(entry_name, lfn_cnt - idx, idx == 0, csum, &lfn_raw);
                    try writeRawSlot(block_io, run.slots[idx], &lfn_raw);
                }
            }
            try writeRawSlot(block_io, run.slots[lfn_cnt], raw_short);
            return run.extended_clusters;
        }

        fn writeRawSlot(block_io: BlockIo, slot: SlotLoc, raw: *const [32]u8) FileOpsError!void {
            var sec: [SECTOR_SIZE]u8 = undefined;
            try readSector(block_io, slot.lba, &sec);
            @memcpy(sec[slot.offset .. slot.offset + 32], raw);
            try writeSector(block_io, slot.lba, &sec);
        }

        fn deleteFoundSlots(block_io: BlockIo, found: *const FoundEntry) FileOpsError!void {
            var sec: [SECTOR_SIZE]u8 = undefined;
            try readSector(block_io, found.short_slot.lba, &sec);
            sec[found.short_slot.offset] = 0xE5;
            try writeSector(block_io, found.short_slot.lba, &sec);
            for (0..found.lfn_count) |i_idx| {
                const i: u8 = @intCast(i_idx);
                const sl = found.lfn_slots[i];
                try readSector(block_io, sl.lba, &sec);
                sec[sl.offset] = 0xE5;
                try writeSector(block_io, sl.lba, &sec);
            }
        }

        fn updateDotDotPointer(vol: *const FatVol, block_io: BlockIo, dir_clus: u32, new_parent: u32) FileOpsError!void {
            const dd = (try findInDir(vol, block_io, dir_clus, .dotdot)) orelse return;
            var raw = dd.raw_short;
            std.mem.writeInt(u16, raw[20..22], @truncate(new_parent >> 16), .little);
            std.mem.writeInt(u16, raw[26..28], @truncate(new_parent & 0xFFFF), .little);
            try writeRawSlot(block_io, dd.short_slot, &raw);
        }

        fn isClusterAncestorViaDotDot(vol: *const FatVol, block_io: BlockIo, start_clus: u32, candidate: u32) FileOpsError!bool {
            var cur = start_clus;
            for (0..max_dir_depth) |_| {
                if (cur == candidate) return true;
                if (cur == 0 or cur == vol.bpb.root_cluster) return false;
                const dd = (try findInDir(vol, block_io, cur, .dotdot)) orelse return false;
                if (dd.first_cluster == 0 or dd.first_cluster == cur) return false;
                cur = dd.first_cluster;
            }
            // Fail-closed at MAX_DIR_DEPTH so corrupt/cyclic `..` chains never allow illegal moves.
            return true;
        }

        fn allocCluster(vol: *const FatVol, block_io: BlockIo) FileOpsError!u32 {
            var sec: [SECTOR_SIZE]u8 = undefined;
            const max_clus: u64 = @as(u64, vol.bpb.total_clusters) + 2;
            for (0..vol.bpb.fat_size_sectors) |fat_sec_idx| {
                const fat_sec: u32 = @intCast(fat_sec_idx);
                const base_clus: u64 = @as(u64, fat_sec) * 128;
                if (base_clus >= max_clus) break;
                try readSector(block_io, vol.bpb.fat_start_lba + fat_sec, &sec);
                for (0..128) |idx| {
                    const clus = base_clus + idx;
                    if (clus < 2) continue;
                    if (clus >= max_clus) break;
                    if ((std.mem.readInt(u32, sec[idx * 4 ..][0..4], .little) & 0x0FFF_FFFF) == 0) {
                        const chosen: u32 = @intCast(clus);
                        try writeFatAll(vol, block_io, chosen, 0x0FFF_FFFF);
                        return chosen;
                    }
                }
            }
            return FileOpsError.DiskFull;
        }

        fn writeFatAll(vol: *const FatVol, block_io: BlockIo, clus: u32, val_28: u32) FileOpsError!void {
            const byte_off: u64 = @as(u64, clus) * 4;
            const sec_off: u32 = @intCast(byte_off / SECTOR_SIZE);
            const ent_off: usize = @intCast(byte_off % SECTOR_SIZE);
            if (sec_off >= vol.bpb.fat_size_sectors) return FileOpsError.BadCluster;
            var sec: [SECTOR_SIZE]u8 = undefined;
            for (0..vol.bpb.num_fats) |copy_idx| {
                const copy: u8 = @intCast(copy_idx);
                const lba = vol.bpb.fat_start_lba + @as(u32, copy) * vol.bpb.fat_size_sectors + sec_off;
                try readSector(block_io, lba, &sec);
                const prev = std.mem.readInt(u32, sec[ent_off..][0..4], .little);
                std.mem.writeInt(u32, sec[ent_off..][0..4], (prev & 0xF000_0000) | (val_28 & 0x0FFF_FFFF), .little);
                try writeSector(block_io, lba, &sec);
            }
        }

        fn freeChain(vol: *const FatVol, block_io: BlockIo, start_clus: u32) FileOpsError!u32 {
            var freed: u32 = 0;
            var cur: ?u32 = start_clus;
            while (cur) |clus| {
                if (clus < 2 or clus - 2 >= vol.bpb.total_clusters) break;
                const nxt = nextClusterChecked(vol, block_io, clus) catch null;
                try writeFatAll(vol, block_io, clus, 0);
                freed += 1;
                cur = nxt;
                if (freed > vol.bpb.total_clusters) break;
            }
            return freed;
        }

        fn adjustFsInfoFreeCount(vol: *const FatVol, block_io: BlockIo, delta: i64, next_hint: ?u32) FileOpsError!void {
            if (vol.bpb.reserved_sectors < 2) return;
            const lba = vol.bpb.partition_lba + 1;
            var sec: [SECTOR_SIZE]u8 = undefined;
            try readSector(block_io, lba, &sec);
            if (std.mem.readInt(u32, sec[0..4], .little) != fsinfo_lead_sig or
                std.mem.readInt(u32, sec[fsinfo_off_struct..][0..4], .little) != fsinfo_struct_sig or
                std.mem.readInt(u32, sec[fsinfo_off_trail..][0..4], .little) != fsinfo_trail_sig) return;
            const cur_free = std.mem.readInt(u32, sec[fsinfo_off_free..][0..4], .little);
            if (cur_free != fsinfo_unknown and cur_free <= vol.bpb.total_clusters) {
                std.mem.writeInt(u32, sec[fsinfo_off_free..][0..4], @intCast(std.math.clamp(@as(i64, cur_free) + delta, 0, @as(i64, vol.bpb.total_clusters))), .little);
            }
            if (next_hint) |hint| {
                if (hint >= 2 and hint < vol.bpb.total_clusters + 2) std.mem.writeInt(u32, sec[fsinfo_off_next..][0..4], hint, .little);
            }
            try writeSector(block_io, lba, &sec);
        }

        fn streamClusterChainToWriter(vol: *const FatVol, block_io: BlockIo, first_clus: u32, total_bytes: u32, scratch: []u8, writer: *AtomicWriter, crc: *std.hash.Crc32) FileOpsError!void {
            if (total_bytes == 0) return;
            var rem: u32 = total_bytes;
            var walk = ClusterWalker.init(first_clus);
            var cur_clus: ?u32 = try walk.next(vol, block_io);
            var sec_in_clus: u32 = 0;
            var byte_in_sec: usize = 0;
            var sec: [SECTOR_SIZE]u8 = undefined;
            var sec_loaded = false;
            while (rem > 0) {
                var filled: usize = 0;
                while (filled < scratch.len and rem > 0) {
                    const clus = cur_clus orelse return FileOpsError.BadCluster;
                    if (!sec_loaded) {
                        try readSector(block_io, (try clusterToLba(vol, clus)) + sec_in_clus, &sec);
                        sec_loaded = true;
                    }
                    const take = @min(@min(SECTOR_SIZE - byte_in_sec, scratch.len - filled), @as(usize, @intCast(rem)));
                    @memcpy(scratch[filled .. filled + take], sec[byte_in_sec .. byte_in_sec + take]);
                    filled += take;
                    rem -= @intCast(take);
                    byte_in_sec += take;
                    if (byte_in_sec >= SECTOR_SIZE) {
                        byte_in_sec = 0;
                        sec_loaded = false;
                        sec_in_clus += 1;
                        if (sec_in_clus >= vol.bpb.sectors_per_cluster) {
                            sec_in_clus = 0;
                            cur_clus = try walk.next(vol, block_io);
                        }
                    }
                }
                if (filled > 0) {
                    crc.update(scratch[0..filled]);
                    writer.write(scratch[0..filled]) catch |err| return mapAtomicError(err);
                }
            }
        }

        fn pickUnusedStageName83(vol: *const FatVol, block_io: BlockIo, dir_clus: u32, out_buf: *[12]u8) FileOpsError![]const u8 {
            var n: u16 = 1;
            while (n <= 9999) : (n += 1) {
                const candidate = std.fmt.bufPrint(out_buf, "~CPY{d:0>4}.TMP", .{n}) catch unreachable;
                var sh: [11]u8 = undefined;
                _ = tryEncodeExactUpper83(candidate, &sh);
                if ((try findInDir(vol, block_io, dir_clus, .{ .by_short = .{ .short = &sh, .exclude = null } })) == null) return candidate;
            }
            return FileOpsError.DirectoryFull;
        }

        fn mapAtomicError(err: Comms.AtomicError) FileOpsError {
            return switch (err) {
                error.WriteProtected => FileOpsError.WriteProtected,
                error.DiskFull => FileOpsError.DiskFull,
                error.CrcMismatch => FileOpsError.CrcMismatch,
                error.InvalidFileName => FileOpsError.InvalidFileName,
                error.DirectoryFull => FileOpsError.DirectoryFull,
                error.InvalidPath => FileOpsError.InvalidPath,
                error.NotFound => FileOpsError.NotFound,
                error.NotADirectory => FileOpsError.NotADirectory,
                error.IsADirectory => FileOpsError.IsADirectory,
                error.BadCluster => FileOpsError.BadCluster,
                error.ClusterLoopDetected => FileOpsError.ClusterLoopDetected,
                else => FileOpsError.IoFailed,
            };
        }
    };
}

fn sortDirItems(items: []DirItem, sort: SortMode) void {
    if (items.len < 2) return;
    for (1..items.len) |i| {
        const key = items[i];
        var j = i;
        while (j > 0 and itemLessThan(&key, &items[j - 1], sort)) : (j -= 1) items[j] = items[j - 1];
        items[j] = key;
    }
}
fn itemLessThan(a: *const DirItem, b: *const DirItem, sort: SortMode) bool {
    if (a.is_dir != b.is_dir) return a.is_dir;
    return switch (sort) {
        .name => orderName(a.name(), b.name()) == .lt,
        .size => if (a.size_bytes != b.size_bytes) a.size_bytes < b.size_bytes else orderName(a.name(), b.name()) == .lt,
        .kind => if (a.kind != b.kind) @backingInt(a.kind) < @backingInt(b.kind) else orderName(a.name(), b.name()) == .lt,
    };
}

test "fat32_names sub-module tests" {
    _ = fat32_names;
}

test "classifyKind and validateEntryName reject illegal names and classify extensions" {
    try std.testing.expectEqual(DirItemKind.dir, classifyKind("BOOKS", true));
    try std.testing.expectEqual(DirItemKind.book, classifyKind("Frankenstein.epub", false));
    try std.testing.expectEqual(DirItemKind.book, classifyKind("COMIC.CBZ", false));
    try std.testing.expectEqual(DirItemKind.book, classifyKind("notes.txt", false));
    try std.testing.expectEqual(DirItemKind.audio, classifyKind("01_Bach.FLAC", false));
    try std.testing.expectEqual(DirItemKind.audio, classifyKind("track.wav", false));
    try std.testing.expectEqual(DirItemKind.audio, classifyKind("song.mp3", false));
    try std.testing.expectEqual(DirItemKind.image, classifyKind("IMG_0001.PGM", false));
    try std.testing.expectEqual(DirItemKind.image, classifyKind("cover.jpeg", false));
    try std.testing.expectEqual(DirItemKind.app_pkg, classifyKind("chess.fwapp", false));
    try std.testing.expectEqual(DirItemKind.app_pkg, classifyKind("CALC.FWA", false));
    try std.testing.expectEqual(DirItemKind.other, classifyKind("README.MD", false));

    try validateEntryName("BOOKS");
    try validateEntryName("My Long App v1.2.fwapp");
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName(""));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("."));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName(".."));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("a/b"));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("a\\b"));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("bad:name"));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("bad*name"));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("bad?name"));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("bad<name>"));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("bad|name"));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("trailing."));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName(" leading"));
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName("trailing "));
    const too_long: [max_name_len + 1]u8 = @splat('A');
    try std.testing.expectError(FileOpsError.InvalidFileName, validateEntryName(&too_long));
}

const TestComms = struct {
    pub const BusError = error{ IoError, Timeout, NotReady, BufferFull, MediaRemoved, OutOfRange, WriteProtected };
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
        name_buf: [max_name_len]u8 = @splat(0),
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
                const clus = self.cur_cluster orelse return Fat32Error.BadCluster;
                const lba = try self.vol.bpb.clusterToLba(clus);
                var sec: [SECTOR_SIZE]u8 = undefined;
                self.vol.io.readSector(self.vol.io.ptr, lba + self.sec_in_clus, &sec) catch return Fat32Error.IoFailed;
                const take = @min(@min(SECTOR_SIZE - self.byte_in_sec, out.len - got), @as(usize, @intCast(self.rem)));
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
            var cnt: usize = 0;
            var lfn = LfnReader{};
            var cur: ?u32 = dir_clus;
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
                            lfn.reset();
                            continue;
                        }
                        if (ent[11] == 0x0F) {
                            lfn.feed(ent);
                            continue;
                        }
                        if ((ent[11] & 0x08) != 0) {
                            lfn.reset();
                            continue;
                        }
                        var item = DirEntry{
                            .is_dir = (ent[11] & 0x10) != 0,
                            .first_cluster = readEntryCluster(ent),
                            .file_size = std.mem.readInt(u32, ent[28..32], .little),
                        };
                        item.name_len = lfn.finalize(lfnChecksum(ent[0..11]), &item.name_buf) orelse decodeShortName(ent[0..11], &item.name_buf);
                        lfn.reset();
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
            if (path.len == 0 or path[0] != '/') return Fat32Error.InvalidPath;
            var cur = DirEntry{ .is_dir = true, .first_cluster = self.bpb.root_cluster };
            var it = std.mem.splitScalar(u8, path[1..], '/');
            var buf: [64]DirEntry = undefined;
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

    pub const AtomicFileWriter = struct {
        vol: *Fat32Volume,
        dir_cluster: u32,
        final_short: [11]u8,
        temp_short: [11]u8,
        temp_lba: u32 = 0,
        temp_off: usize = 0,
        first_clus: u32 = 0,
        cur_clus: u32 = 0,
        sec_in_clus: u32 = 0,
        byte_in_sec: usize = 0,
        stage: [SECTOR_SIZE]u8 = @splat(0),
        written: u32 = 0,
        crc: std.hash.Crc32 = std.hash.Crc32.init(),
        finalized: bool = false,

        pub fn begin(vol: *Fat32Volume, dir_path: []const u8, fname: []const u8, seq: u16) AtomicError!@This() {
            if (vol.io.isWriteProtected(vol.io.ptr)) return AtomicError.WriteProtected;
            const de = try vol.statPath(dir_path);
            if (!de.is_dir) return AtomicError.NotADirectory;
            var final_sh: [11]u8 = undefined;
            if (!encode83Upper(fname, &final_sh)) return AtomicError.InvalidFileName;
            var tmp_buf: [12]u8 = undefined;
            const tmp_name = std.fmt.bufPrint(&tmp_buf, "~TMP{X:0>4}.TMP", .{seq}) catch unreachable;
            var tmp_sh: [11]u8 = undefined;
            _ = encode83Upper(tmp_name, &tmp_sh);

            const slot = try reserveSlot(vol, de.first_cluster);
            var sec: [SECTOR_SIZE]u8 = undefined;
            vol.io.readSector(vol.io.ptr, slot.lba, &sec) catch return AtomicError.IoFailed;
            writeDirEntryBytes(sec[slot.off .. slot.off + 32], &tmp_sh, 0x20, 0, 0);
            vol.io.writeSector(vol.io.ptr, slot.lba, &sec) catch return AtomicError.IoFailed;

            return .{
                .vol = vol,
                .dir_cluster = de.first_cluster,
                .final_short = final_sh,
                .temp_short = tmp_sh,
                .temp_lba = slot.lba,
                .temp_off = slot.off,
            };
        }

        fn encode83Upper(name: []const u8, out: *[11]u8) bool {
            if (name.len == 0 or name.len > 12) return false;
            const dot = std.mem.indexOfScalar(u8, name, '.');
            const stem = if (dot) |d| name[0..d] else name;
            const ext = if (dot) |d| name[d + 1 ..] else "";
            if (stem.len == 0 or stem.len > 8 or ext.len > 3) return false;
            if (dot != null and std.mem.indexOfScalar(u8, ext, '.') != null) return false;
            @memset(out, ' ');
            for (stem, 0..) |c, i| {
                const up = std.ascii.toUpper(c);
                if (!isValidFat83Char(up)) return false;
                out[i] = up;
            }
            for (ext, 0..) |c, i| {
                const up = std.ascii.toUpper(c);
                if (!isValidFat83Char(up)) return false;
                out[8 + i] = up;
            }
            return true;
        }

        fn reserveSlot(vol: *Fat32Volume, dir_clus: u32) AtomicError!struct { lba: u32, off: usize } {
            var sec: [SECTOR_SIZE]u8 = undefined;
            var cur: ?u32 = dir_clus;
            while (cur) |c| {
                const base = try vol.bpb.clusterToLba(c);
                for (0..vol.bpb.sectors_per_cluster) |s_idx| {
                    const s: u32 = @intCast(s_idx);
                    const lba = base + s;
                    vol.io.readSector(vol.io.ptr, lba, &sec) catch return AtomicError.IoFailed;
                    var off: usize = 0;
                    while (off < SECTOR_SIZE) : (off += 32) {
                        if (sec[off] == 0x00 or sec[off] == 0xE5) return .{ .lba = lba, .off = off };
                    }
                }
                cur = try vol.nextCluster(c);
            }
            return AtomicError.DirectoryFull;
        }

        fn writeFat(vol: *Fat32Volume, clus: u32, val: u32) AtomicError!void {
            const so: u32 = @intCast((clus * 4) / SECTOR_SIZE);
            const eo: usize = @intCast((clus * 4) % SECTOR_SIZE);
            var sec: [SECTOR_SIZE]u8 = undefined;
            for (0..vol.bpb.num_fats) |copy_idx| {
                const copy: u8 = @intCast(copy_idx);
                const lba = vol.bpb.fat_start_lba + @as(u32, copy) * vol.bpb.fat_size_sectors + so;
                vol.io.readSector(vol.io.ptr, lba, &sec) catch return AtomicError.IoFailed;
                std.mem.writeInt(u32, sec[eo..][0..4], val, .little);
                vol.io.writeSector(vol.io.ptr, lba, &sec) catch return AtomicError.IoFailed;
            }
        }

        fn allocOne(self: *@This()) AtomicError!u32 {
            var sec: [SECTOR_SIZE]u8 = undefined;
            for (2..self.vol.bpb.total_clusters + 2) |c_idx| {
                const c: u32 = @intCast(c_idx);
                const so: u32 = @intCast((c * 4) / SECTOR_SIZE);
                const eo: usize = @intCast((c * 4) % SECTOR_SIZE);
                self.vol.io.readSector(self.vol.io.ptr, self.vol.bpb.fat_start_lba + so, &sec) catch return AtomicError.IoFailed;
                if ((std.mem.readInt(u32, sec[eo..][0..4], .little) & 0x0FFF_FFFF) == 0) {
                    try writeFat(self.vol, c, 0x0FFF_FFFF);
                    return c;
                }
            }
            return AtomicError.DiskFull;
        }

        fn freeChainLocal(vol: *Fat32Volume, start: u32) void {
            var cur: ?u32 = start;
            while (cur) |c| {
                const nxt = vol.nextCluster(c) catch null;
                writeFat(vol, c, 0) catch break;
                cur = nxt;
            }
        }

        pub fn write(self: *@This(), data: []const u8) AtomicError!void {
            var off: usize = 0;
            while (off < data.len) {
                if (self.cur_clus == 0) {
                    self.first_clus = try self.allocOne();
                    self.cur_clus = self.first_clus;
                } else if (self.sec_in_clus >= self.vol.bpb.sectors_per_cluster) {
                    const nxt = try self.allocOne();
                    try writeFat(self.vol, self.cur_clus, nxt);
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

        pub fn commit(self: *@This(), opts: CommitOptions) AtomicError!CommitReceipt {
            if (self.byte_in_sec > 0) {
                const lba = try self.vol.bpb.clusterToLba(self.cur_clus);
                self.vol.io.writeSector(self.vol.io.ptr, lba + self.sec_in_clus, &self.stage) catch return AtomicError.IoFailed;
            }
            if (self.vol.io.syncHardware) |f| f(self.vol.io.ptr) catch return AtomicError.IoFailed;

            const stream_crc = self.crc.final();
            if (opts.expected_crc32) |exp| {
                if (stream_crc != exp) {
                    self.abort();
                    return AtomicError.CrcMismatch;
                }
            }
            if (opts.verify_readback and self.written > 0) {
                var rb = std.hash.Crc32.init();
                var rem: u32 = self.written;
                var cur: ?u32 = self.first_clus;
                var s_in_c: u32 = 0;
                var sec: [SECTOR_SIZE]u8 = undefined;
                while (rem > 0) {
                    const c = cur orelse return AtomicError.BadCluster;
                    const lba = try self.vol.bpb.clusterToLba(c);
                    self.vol.io.readSector(self.vol.io.ptr, lba + s_in_c, &sec) catch return AtomicError.IoFailed;
                    const take = @min(SECTOR_SIZE, @as(usize, @intCast(rem)));
                    rb.update(sec[0..take]);
                    rem -= @intCast(take);
                    s_in_c += 1;
                    if (s_in_c >= self.vol.bpb.sectors_per_cluster) {
                        s_in_c = 0;
                        cur = try self.vol.nextCluster(c);
                    }
                }
                if (rb.final() != stream_crc) {
                    self.abort();
                    return AtomicError.CrcMismatch;
                }
            }

            var replaced = false;
            var sec: [SECTOR_SIZE]u8 = undefined;
            var cur_d: ?u32 = self.dir_cluster;
            outer: while (cur_d) |dc| {
                const base = try self.vol.bpb.clusterToLba(dc);
                for (0..self.vol.bpb.sectors_per_cluster) |s_idx| {
                    const s: u32 = @intCast(s_idx);
                    const lba = base + s;
                    self.vol.io.readSector(self.vol.io.ptr, lba, &sec) catch return AtomicError.IoFailed;
                    var off: usize = 0;
                    while (off < SECTOR_SIZE) : (off += 32) {
                        if (sec[off] == 0x00) break :outer;
                        if (sec[off] == 0xE5 or sec[off + 11] == 0x0F) continue;
                        if (std.mem.eql(u8, sec[off .. off + 11], &self.final_short)) {
                            const old_clus = readEntryCluster(sec[off .. off + 32]);
                            writeDirEntryBytes(sec[off .. off + 32], &self.final_short, 0x20, self.first_clus, self.written);
                            self.vol.io.writeSector(self.vol.io.ptr, lba, &sec) catch return AtomicError.IoFailed;
                            self.vol.io.readSector(self.vol.io.ptr, self.temp_lba, &sec) catch return AtomicError.IoFailed;
                            sec[self.temp_off] = 0xE5;
                            self.vol.io.writeSector(self.vol.io.ptr, self.temp_lba, &sec) catch return AtomicError.IoFailed;
                            if (old_clus >= 2 and old_clus != self.first_clus) freeChainLocal(self.vol, old_clus);
                            replaced = true;
                            break :outer;
                        }
                    }
                }
                cur_d = try self.vol.nextCluster(dc);
            }

            if (!replaced) {
                self.vol.io.readSector(self.vol.io.ptr, self.temp_lba, &sec) catch return AtomicError.IoFailed;
                writeDirEntryBytes(sec[self.temp_off .. self.temp_off + 32], &self.final_short, 0x20, self.first_clus, self.written);
                self.vol.io.writeSector(self.vol.io.ptr, self.temp_lba, &sec) catch return AtomicError.IoFailed;
            }
            if (self.vol.io.syncHardware) |f| f(self.vol.io.ptr) catch {};
            self.finalized = true;
            return .{
                .bytes_written = self.written,
                .crc32 = stream_crc,
                .first_cluster = self.first_clus,
                .replaced_existing = replaced,
            };
        }

        pub fn abort(self: *@This()) void {
            if (self.finalized) return;
            var sec: [SECTOR_SIZE]u8 = undefined;
            if (self.vol.io.readSector(self.vol.io.ptr, self.temp_lba, &sec)) |_| {
                sec[self.temp_off] = 0xE5;
                self.vol.io.writeSector(self.vol.io.ptr, self.temp_lba, &sec) catch {};
            } else |_| {}
            if (self.first_clus >= 2) freeChainLocal(self.vol, self.first_clus);
            self.finalized = true;
        }
    };
};

const TestRamDisk = struct {
    sectors: [128][SECTOR_SIZE]u8 = @splat(@splat(0)),
    inserted: bool = true,
    wp: bool = false,
    syncs: u32 = 0,

    fn formatFat32(self: *@This()) void {
        @memset(std.mem.asBytes(&self.sectors), 0);
        var b = &self.sectors[0];
        std.mem.writeInt(u16, b[11..13], 512, .little);
        b[13] = 1;
        std.mem.writeInt(u16, b[14..16], 4, .little);
        b[16] = 2;
        std.mem.writeInt(u32, b[32..36], 128, .little);
        std.mem.writeInt(u32, b[36..40], 2, .little);
        std.mem.writeInt(u32, b[44..48], 2, .little);
        b[510] = 0x55;
        b[511] = 0xAA;

        var fsi = &self.sectors[1];
        std.mem.writeInt(u32, fsi[0..4], fsinfo_lead_sig, .little);
        std.mem.writeInt(u32, fsi[fsinfo_off_struct..][0..4], fsinfo_struct_sig, .little);
        std.mem.writeInt(u32, fsi[fsinfo_off_free..][0..4], 119, .little);
        std.mem.writeInt(u32, fsi[fsinfo_off_next..][0..4], 3, .little);
        std.mem.writeInt(u32, fsi[fsinfo_off_trail..][0..4], fsinfo_trail_sig, .little);

        for ([_]usize{ 4, 6 }) |fat_lba| {
            std.mem.writeInt(u32, self.sectors[fat_lba][0..4], 0x0FFF_FFF8, .little);
            std.mem.writeInt(u32, self.sectors[fat_lba][4..8], 0x0FFF_FFFF, .little);
            std.mem.writeInt(u32, self.sectors[fat_lba][8..12], 0x0FFF_FFFF, .little);
        }
    }

    fn fsInfoFreeCount(self: *const @This()) u32 {
        return std.mem.readInt(u32, self.sectors[1][fsinfo_off_free..][0..4], .little);
    }

    fn countFat0Free(self: *const @This()) u32 {
        var free: u32 = 0;
        for (2..122) |clus_idx| {
            const clus: u32 = @intCast(clus_idx);
            const so: usize = @intCast((clus * 4) / SECTOR_SIZE);
            const eo: usize = @intCast((clus * 4) % SECTOR_SIZE);
            if ((std.mem.readInt(u32, self.sectors[4 + so][eo..][0..4], .little) & 0x0FFF_FFFF) == 0) free += 1;
        }
        return free;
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
        @memset(cid, 0x22);
        @memset(csd, 0);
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

fn writeTestFile(vol: *TestComms.Fat32Volume, dir_path: []const u8, fname_83: []const u8, payload: []const u8) !TestComms.CommitReceipt {
    var w = try TestComms.AtomicFileWriter.begin(vol, dir_path, fname_83, 1);
    errdefer w.abort();
    try w.write(payload);
    return try w.commit(.{ .verify_readback = true });
}

fn readTestFile(vol: *TestComms.Fat32Volume, abs_path: []const u8, out: []u8) ![]u8 {
    var f = try vol.openFile(abs_path);
    const n = try f.read(out);
    return out[0..n];
}

test "SdFileOps createDir, listDirEntries sorting/filtering, and removeEmptyDir" {
    const Ops = SdFileOps(TestComms);
    var disk = TestRamDisk{};
    disk.formatFat32();
    const io = disk.io();
    var vol = try TestComms.Fat32Volume.mount(io, .{ .enforce_min_fat32_clusters = false });

    writeDirEntryBytes(disk.sectors[8][0..32], "RA8SD      ", 0x08, 0, 0);
    writeDirEntryBytes(disk.sectors[8][32..64], ".HIDDEN    ", 0x20, 0, 0);

    try std.testing.expectEqual(@as(u32, 119), disk.fsInfoFreeCount());
    try Ops.createDir(&vol, io, "/", "BOOKS");
    try Ops.createDir(&vol, io, "/", "APPS");
    try Ops.createDir(&vol, io, "/APPS", "INSTALLED");
    try std.testing.expectEqual(@as(u32, 116), disk.fsInfoFreeCount());
    try std.testing.expectEqual(@as(u32, 116), disk.countFat0Free());
    try std.testing.expectError(FileOpsError.AlreadyExists, Ops.createDir(&vol, io, "/", "books"));

    const wav_data: [800]u8 = @splat('A');
    const fwa_data: [120]u8 = @splat('B');
    _ = try writeTestFile(&vol, "/", "ZEBRA.TXT", "tiny");
    _ = try writeTestFile(&vol, "/", "ALBUM.WAV", &wav_data);
    _ = try writeTestFile(&vol, "/", "PHOTO.PGM", "P5\n2 2\n255\n1234");
    _ = try writeTestFile(&vol, "/", "TOOL.FWA", &fwa_data);

    var items_buf: [16]DirItem = undefined;

    const by_name = try Ops.listDirEntries(&vol, io, "/", &items_buf, .name);
    try std.testing.expectEqual(@as(usize, 6), by_name.len);
    try std.testing.expect(by_name[0].is_dir);
    try std.testing.expectEqualStrings("APPS", by_name[0].name());
    try std.testing.expect(by_name[1].is_dir);
    try std.testing.expectEqualStrings("BOOKS", by_name[1].name());
    try std.testing.expectEqualStrings("ALBUM.WAV", by_name[2].name());
    try std.testing.expectEqual(DirItemKind.audio, by_name[2].kind);
    try std.testing.expectEqualStrings("PHOTO.PGM", by_name[3].name());
    try std.testing.expectEqual(DirItemKind.image, by_name[3].kind);
    try std.testing.expectEqualStrings("TOOL.FWA", by_name[4].name());
    try std.testing.expectEqual(DirItemKind.app_pkg, by_name[4].kind);
    try std.testing.expectEqualStrings("ZEBRA.TXT", by_name[5].name());
    try std.testing.expectEqual(DirItemKind.book, by_name[5].kind);

    const by_size = try Ops.listDirEntries(&vol, io, "/", &items_buf, .size);
    try std.testing.expectEqualStrings("ZEBRA.TXT", by_size[2].name());
    try std.testing.expectEqual(@as(u32, 4), by_size[2].size_bytes);
    try std.testing.expectEqualStrings("PHOTO.PGM", by_size[3].name());
    try std.testing.expectEqualStrings("TOOL.FWA", by_size[4].name());
    try std.testing.expectEqualStrings("ALBUM.WAV", by_size[5].name());

    const by_kind = try Ops.listDirEntries(&vol, io, "/", &items_buf, .kind);
    try std.testing.expectEqual(DirItemKind.book, by_kind[2].kind);
    try std.testing.expectEqual(DirItemKind.audio, by_kind[3].kind);
    try std.testing.expectEqual(DirItemKind.image, by_kind[4].kind);
    try std.testing.expectEqual(DirItemKind.app_pkg, by_kind[5].kind);

    try std.testing.expectError(FileOpsError.NotFound, Ops.listDirEntries(&vol, io, "/NOPE", &items_buf, .name));
    try std.testing.expectError(FileOpsError.NotADirectory, Ops.listDirEntries(&vol, io, "/ZEBRA.TXT", &items_buf, .name));

    try std.testing.expectError(FileOpsError.DirectoryNotEmpty, Ops.removeEmptyDir(&vol, io, "/", "APPS"));
    try std.testing.expectError(FileOpsError.NotADirectory, Ops.removeEmptyDir(&vol, io, "/", "ZEBRA.TXT"));

    // A directory containing only a hidden dot-file is still NOT empty.
    try Ops.createDir(&vol, io, "/", "DOTDIR");
    const dot_ent = try vol.statPath("/DOTDIR");
    const dot_lba = try vol.bpb.clusterToLba(dot_ent.first_cluster);
    writeDirEntryBytes(disk.sectors[dot_lba][64..96], ".SECRET    ", 0x20, 0, 0);
    try std.testing.expectError(FileOpsError.DirectoryNotEmpty, Ops.removeEmptyDir(&vol, io, "/", "DOTDIR"));
    disk.sectors[dot_lba][64] = 0xE5;
    try Ops.removeEmptyDir(&vol, io, "/", "DOTDIR");

    const free_before_rm = disk.fsInfoFreeCount();
    try Ops.removeEmptyDir(&vol, io, "/APPS", "INSTALLED");
    try std.testing.expectEqual(free_before_rm + 1, disk.fsInfoFreeCount());
    try Ops.removeEmptyDir(&vol, io, "/", "APPS");
    try std.testing.expectEqual(free_before_rm + 2, disk.fsInfoFreeCount());
    try std.testing.expectError(FileOpsError.NotFound, Ops.removeEmptyDir(&vol, io, "/", "APPS"));
}

test "SdFileOps renameEntry handles 8.3, LFN, case-only rename, preserves cluster/size, and rejects bad names" {
    const Ops = SdFileOps(TestComms);
    var disk = TestRamDisk{};
    disk.formatFat32();
    const io = disk.io();
    var vol = try TestComms.Fat32Volume.mount(io, .{ .enforce_min_fat32_clusters = false });

    try Ops.createDir(&vol, io, "/", "BOOKS");
    var payload: [624]u8 = @splat('X');
    @memcpy(payload[0..24], "Frankenstein chapter 1: ");
    const rec = try writeTestFile(&vol, "/BOOKS", "BOOK1.TXT", &payload);
    _ = try writeTestFile(&vol, "/BOOKS", "OTHER.TXT", "other");

    try Ops.renameEntry(&vol, io, "/BOOKS", "BOOK1.TXT", "NOVEL.TXT");
    const st1 = try vol.statPath("/BOOKS/NOVEL.TXT");
    try std.testing.expectEqual(rec.first_cluster, st1.first_cluster);
    try std.testing.expectEqual(@as(u32, payload.len), st1.file_size);
    try std.testing.expectError(TestComms.Fat32Error.NotFound, vol.statPath("/BOOKS/BOOK1.TXT"));

    try Ops.renameEntry(&vol, io, "/BOOKS", "NOVEL.TXT", "Mary Shelley - Frankenstein.epub");
    const st2 = try vol.statPath("/BOOKS/Mary Shelley - Frankenstein.epub");
    try std.testing.expectEqual(rec.first_cluster, st2.first_cluster);
    try std.testing.expectEqual(@as(u32, payload.len), st2.file_size);

    // Case-only rename on LFN updates display casing while preserving cluster & size.
    try Ops.renameEntry(&vol, io, "/BOOKS", "Mary Shelley - Frankenstein.epub", "mary shelley - frankenstein.epub");
    var list_buf: [8]DirItem = undefined;
    const listed = try Ops.listDirEntries(&vol, io, "/BOOKS", &list_buf, .name);
    try std.testing.expectEqualStrings("mary shelley - frankenstein.epub", listed[0].name());
    try std.testing.expectEqual(rec.first_cluster, listed[0].first_cluster);

    try Ops.renameEntry(&vol, io, "/BOOKS", "mary shelley - frankenstein.epub", "Frankenstein (1818).epub");
    var read_buf: [1024]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &payload, try readTestFile(&vol, "/BOOKS/Frankenstein (1818).epub", &read_buf));
    try Ops.renameEntry(&vol, io, "/BOOKS", "Frankenstein (1818).epub", "FINAL.TXT");
    const st3 = try vol.statPath("/BOOKS/FINAL.TXT");
    try std.testing.expectEqual(rec.first_cluster, st3.first_cluster);
    try std.testing.expectEqual(@as(u32, payload.len), st3.file_size);

    const too_long: [129]u8 = @splat('Z');
    try std.testing.expectError(FileOpsError.AlreadyExists, Ops.renameEntry(&vol, io, "/BOOKS", "FINAL.TXT", "OTHER.TXT"));
    try std.testing.expectError(FileOpsError.AlreadyExists, Ops.renameEntry(&vol, io, "/BOOKS", "FINAL.TXT", "FINAL.TXT"));
    try std.testing.expectError(FileOpsError.InvalidFileName, Ops.renameEntry(&vol, io, "/BOOKS", "FINAL.TXT", ""));
    try std.testing.expectError(FileOpsError.InvalidFileName, Ops.renameEntry(&vol, io, "/BOOKS", "FINAL.TXT", "A/B"));
    try std.testing.expectError(FileOpsError.InvalidFileName, Ops.renameEntry(&vol, io, "/BOOKS", "FINAL.TXT", ".."));
    try std.testing.expectError(FileOpsError.InvalidFileName, Ops.renameEntry(&vol, io, "/BOOKS", "FINAL.TXT", "BAD*NAME"));
    try std.testing.expectError(FileOpsError.InvalidFileName, Ops.renameEntry(&vol, io, "/BOOKS", "FINAL.TXT", &too_long));
    try std.testing.expectError(FileOpsError.InvalidPath, Ops.renameEntry(&vol, io, "/BOOKS/..", "FINAL.TXT", "NEW.TXT"));
}

test "SdFileOps moveEntry preserves cluster chain, repairs dotdot, blocks self/descendant move, and persists across remount" {
    const Ops = SdFileOps(TestComms);
    var disk = TestRamDisk{};
    disk.formatFat32();
    const io = disk.io();
    var vol = try TestComms.Fat32Volume.mount(io, .{ .enforce_min_fat32_clusters = false });

    try Ops.createDir(&vol, io, "/", "SRC");
    try Ops.createDir(&vol, io, "/", "DST");
    try Ops.createDir(&vol, io, "/SRC", "SUB");
    try Ops.createDir(&vol, io, "/SRC/SUB", "DEEP");

    var file_payload: [727]u8 = @splat('M');
    @memcpy(file_payload[0..27], "Moved payload across dirs: ");
    const rec = try writeTestFile(&vol, "/SRC/SUB/DEEP", "NOTE.TXT", &file_payload);

    try std.testing.expectError(FileOpsError.InvalidMove, Ops.moveEntry(&vol, io, "/SRC", "SUB", "/SRC/SUB"));
    try std.testing.expectError(FileOpsError.InvalidMove, Ops.moveEntry(&vol, io, "/SRC", "SUB", "/SRC/SUB/DEEP"));

    const sub_before = try vol.statPath("/SRC/SUB");
    const dst_ent = try vol.statPath("/DST");
    const syncs_before = disk.syncs;

    try Ops.moveEntry(&vol, io, "/SRC", "SUB", "/DST");
    try std.testing.expect(disk.syncs >= syncs_before + 3);

    try std.testing.expectError(TestComms.Fat32Error.NotFound, vol.statPath("/SRC/SUB"));
    const sub_after = try vol.statPath("/DST/SUB");
    try std.testing.expectEqual(sub_before.first_cluster, sub_after.first_cluster);

    const sub_lba = try vol.bpb.clusterToLba(sub_after.first_cluster);
    try std.testing.expectEqualStrings("..         ", disk.sectors[sub_lba][32..43]);
    try std.testing.expectEqual(dst_ent.first_cluster, readEntryCluster(disk.sectors[sub_lba][32..64]));

    try Ops.moveEntry(&vol, io, "/DST", "SUB", "/");
    try std.testing.expectEqual(@as(u32, 0), readEntryCluster(disk.sectors[sub_lba][32..64]));

    _ = try writeTestFile(&vol, "/DST", "NOTE.TXT", "existing");
    try std.testing.expectError(FileOpsError.AlreadyExists, Ops.moveEntry(&vol, io, "/SUB/DEEP", "NOTE.TXT", "/DST"));
    try Ops.moveEntry(&vol, io, "/SUB/DEEP", "NOTE.TXT", "/SRC");
    const moved_file = try vol.statPath("/SRC/NOTE.TXT");
    try std.testing.expectEqual(rec.first_cluster, moved_file.first_cluster);

    // Move an LFN directory across directories and verify persistence across cold remount.
    try Ops.createDir(&vol, io, "/SRC", "Long Archive Folder");
    try Ops.moveEntry(&vol, io, "/SRC", "Long Archive Folder", "/DST");

    var vol_remount = try TestComms.Fat32Volume.mount(io, .{ .enforce_min_fat32_clusters = false });
    var read_buf: [1024]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &file_payload, try readTestFile(&vol_remount, "/SRC/NOTE.TXT", &read_buf));
    try std.testing.expect((try vol_remount.statPath("/SUB/DEEP")).is_dir);
    try std.testing.expect((try vol_remount.statPath("/DST/Long Archive Folder")).is_dir);
}

test "SdFileOps copyFileAtomic streams .fwapp packages via AtomicFileWriter with CRC-32 verify and persistence" {
    const Ops = SdFileOps(TestComms);
    var disk = TestRamDisk{};
    disk.formatFat32();
    const io = disk.io();
    var vol = try TestComms.Fat32Volume.mount(io, .{ .enforce_min_fat32_clusters = false });

    try Ops.createDir(&vol, io, "/", "STAGING");
    try Ops.createDir(&vol, io, "/", "APPS");
    try Ops.createDir(&vol, io, "/APPS", "INSTALLED");

    var pkg_v1: [1200]u8 = undefined;
    for (&pkg_v1, 0..) |*b, idx| b.* = @truncate((idx * 17 + 5) & 0xFF);
    _ = try writeTestFile(&vol, "/STAGING", "CHESS.FWA", &pkg_v1);
    try Ops.renameEntry(&vol, io, "/STAGING", "CHESS.FWA", "chess_engine.fwapp");
    _ = try writeTestFile(&vol, "/STAGING", "EMPTY.BIN", "");

    var scratch: [96]u8 = undefined;
    try Ops.copyFileAtomic(&vol, io, "/STAGING", "chess_engine.fwapp", "/APPS/INSTALLED", "chess_engine.fwapp", &scratch);
    try Ops.copyFileAtomic(&vol, io, "/STAGING", "chess_engine.fwapp", "/APPS/INSTALLED", "CHESS.FWA", &scratch);
    try Ops.copyFileAtomic(&vol, io, "/STAGING", "EMPTY.BIN", "/APPS/INSTALLED", "empty.fwapp", &scratch);

    var pkg_v2: [1400]u8 = undefined;
    for (&pkg_v2, 0..) |*b, idx| b.* = @truncate((idx * 31 + 9) & 0xFF);
    _ = try writeTestFile(&vol, "/STAGING", "V2.FWA", &pkg_v2);
    try Ops.copyFileAtomic(&vol, io, "/STAGING", "V2.FWA", "/APPS/INSTALLED", "chess_engine.fwapp", &scratch);

    try std.testing.expectError(FileOpsError.BufferTooSmall, Ops.copyFileAtomic(&vol, io, "/STAGING", "V2.FWA", "/APPS/INSTALLED", "X.FWA", scratch[0..0]));
    try std.testing.expectError(FileOpsError.IsADirectory, Ops.copyFileAtomic(&vol, io, "/APPS", "INSTALLED", "/STAGING", "BAD.FWA", &scratch));
    try std.testing.expectError(FileOpsError.InvalidPath, Ops.copyFileAtomic(&vol, io, "/APPS/../STAGING", "V2.FWA", "/APPS/INSTALLED", "X.FWA", &scratch));
    disk.wp = true;
    try std.testing.expectError(FileOpsError.WriteProtected, Ops.copyFileAtomic(&vol, io, "/STAGING", "V2.FWA", "/APPS/INSTALLED", "WP.FWA", &scratch));
    disk.wp = false;

    var vol2 = try TestComms.Fat32Volume.mount(io, .{ .enforce_min_fat32_clusters = false });
    var out_buf: [2048]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &pkg_v2, try readTestFile(&vol2, "/APPS/INSTALLED/chess_engine.fwapp", &out_buf));
    try std.testing.expectEqualSlices(u8, &pkg_v1, try readTestFile(&vol2, "/APPS/INSTALLED/CHESS.FWA", &out_buf));
    try std.testing.expectEqual(@as(usize, 0), (try readTestFile(&vol2, "/APPS/INSTALLED/empty.fwapp", &out_buf)).len);

    var list_buf: [8]DirItem = undefined;
    const listed = try Ops.listDirEntries(&vol2, io, "/APPS/INSTALLED", &list_buf, .name);
    try std.testing.expectEqual(@as(usize, 3), listed.len);
    try std.testing.expectEqualStrings("CHESS.FWA", listed[0].name());
    try std.testing.expectEqual(DirItemKind.app_pkg, listed[0].kind);
    try std.testing.expectEqualStrings("chess_engine.fwapp", listed[1].name());
    try std.testing.expectEqual(@as(u32, pkg_v2.len), listed[1].size_bytes);
    try std.testing.expectEqualStrings("empty.fwapp", listed[2].name());
    try std.testing.expectEqual(@as(u32, 0), listed[2].size_bytes);
}

test "SdFileOps multi-cluster directory growth keeps FAT0 and FSInfo free counts exact" {
    const Ops = SdFileOps(TestComms);
    var disk = TestRamDisk{};
    disk.formatFat32();
    const io = disk.io();
    var vol = try TestComms.Fat32Volume.mount(io, .{ .enforce_min_fat32_clusters = false });

    try Ops.createDir(&vol, io, "/", "MANY");
    // 1 sector = 16 dir slots (2 used by `.` and `..`), so 16 subdirs forces directory cluster extension.
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        var name_buf: [12]u8 = undefined;
        const nm = std.fmt.bufPrint(&name_buf, "DIR{d:0>2}", .{i}) catch unreachable;
        try Ops.createDir(&vol, io, "/MANY", nm);
    }
    try std.testing.expectEqual(disk.countFat0Free(), disk.fsInfoFreeCount());

    var list_buf: [24]DirItem = undefined;
    const items = try Ops.listDirEntries(&vol, io, "/MANY", &list_buf, .name);
    try std.testing.expectEqual(@as(usize, 16), items.len);
    try std.testing.expectEqualStrings("DIR00", items[0].name());
    try std.testing.expectEqualStrings("DIR15", items[15].name());

    // Remove all 16 subdirs, then remove /MANY (which now has a 2-cluster chain!).
    i = 0;
    while (i < 16) : (i += 1) {
        var name_buf: [12]u8 = undefined;
        const nm = std.fmt.bufPrint(&name_buf, "DIR{d:0>2}", .{i}) catch unreachable;
        try Ops.removeEmptyDir(&vol, io, "/MANY", nm);
    }
    try Ops.removeEmptyDir(&vol, io, "/", "MANY");
    try std.testing.expectEqual(@as(u32, 119), disk.countFat0Free());
    try std.testing.expectEqual(@as(u32, 119), disk.fsInfoFreeCount());
}

test "SdFileOps removeDirRecursive deletes nested non-empty directories and UTF-8 LFN files" {
    const Ops = SdFileOps(TestComms);
    var disk = TestRamDisk{};
    disk.formatFat32();
    const io = disk.io();
    var vol = try TestComms.Fat32Volume.mount(io, .{ .enforce_min_fat32_clusters = false });

    try Ops.createDir(&vol, io, "/", "ALBUMS");
    try Ops.createDir(&vol, io, "/ALBUMS", "NestedDir");
    // Write a UTF-8 CJK filename inside the nested directory.
    const utf8_name = "\xe3\x83\xaf\xe3\x83\xb3\xe3\x83\x94\xe3\x83\xbc\xe3\x82\xb9.cbz";
    var aw = try TestComms.AtomicFileWriter.begin(&vol, "/ALBUMS/NestedDir", "TEMP.BIN", 1);
    try aw.write("chapter data payload");
    _ = try aw.commit(.{ .verify_readback = true });
    try Ops.renameEntry(&vol, io, "/ALBUMS/NestedDir", "TEMP.BIN", utf8_name);

    var items: [8]DirItem = undefined;
    const listed = try Ops.listDirEntries(&vol, io, "/ALBUMS/NestedDir", &items, .name);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings(utf8_name, listed[0].name());

    // removeEmptyDir refuses non-empty folder; removeDirRecursive cleans the entire tree.
    try std.testing.expectError(FileOpsError.DirectoryNotEmpty, Ops.removeEmptyDir(&vol, io, "/", "ALBUMS"));
    try Ops.removeDirRecursive(&vol, io, "/", "ALBUMS");

    const root_items = try Ops.listDirEntries(&vol, io, "/", &items, .name);
    for (root_items) |it| {
        try std.testing.expect(!std.ascii.eqlIgnoreCase(it.name(), "ALBUMS"));
    }
}

test "SdFileOps countDirEntries, queryStorageSpace, and FAT32 mod_date/mod_time extraction" {
    const Ops = SdFileOps(TestComms);
    var disk = TestRamDisk{};
    disk.formatFat32();
    const io = disk.io();
    var vol = try TestComms.Fat32Volume.mount(io, .{ .enforce_min_fat32_clusters = false });

    const sp0 = try Ops.queryStorageSpace(&vol, io);
    try std.testing.expectEqual(@as(u64, 120 * SECTOR_SIZE), sp0.total_bytes);
    try std.testing.expectEqual(@as(u64, 119 * SECTOR_SIZE), sp0.free_bytes);

    try Ops.createDir(&vol, io, "/", "BOOKS");
    var aw = try TestComms.AtomicFileWriter.begin(&vol, "/BOOKS", "DUNE.TXT", 1);
    try aw.write("spice");
    _ = try aw.commit(.{ .verify_readback = true });

    try std.testing.expectEqual(@as(u16, 1), try Ops.countDirEntries(&vol, io, "/BOOKS", 512));
    try std.testing.expectEqual(@as(u16, 1), try Ops.countDirEntries(&vol, io, "/", 512));

    // Stamp FAT32 write date (2026-04-12) and time (14:30:00) onto BOOKS entry in root sector 8.
    const fat_date: u16 = ((2026 - 1980) << 9) | (4 << 5) | 12;
    const fat_time: u16 = (14 << 11) | (30 << 5);
    std.mem.writeInt(u16, disk.sectors[8][22..24], fat_time, .little);
    std.mem.writeInt(u16, disk.sectors[8][24..26], fat_date, .little);

    var items: [4]DirItem = undefined;
    const listed = try Ops.listDirEntries(&vol, io, "/", &items, .name);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(fat_date, listed[0].mod_date);
    try std.testing.expectEqual(fat_time, listed[0].mod_time);
}
