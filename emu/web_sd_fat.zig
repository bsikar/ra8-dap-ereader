//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! FAT32 BPB parser, cached FAT1/FAT2 cluster allocator with FSInfo updates,
//! VFAT LFN + 8.3 directory scanner/writer, and recursive directory walker
//! shared by `emu/web_sd.zig`.
const std = @import("std");
const ra8 = @import("ra8");

const web_sd = @import("web_sd.zig");
const SectorStore = web_sd.SectorStore;
const SdListItem = web_sd.SdListItem;

const sd_card = ra8.components.sd_card;
const sd_dirent = sd_card.dirent;
const sd_fat = sd_card.fat;
const sd_image = sd_card.image;

pub const Fat32Bpb = struct {
    part_lba: u32 = 0,
    spc: u32,
    rsvd: u32,
    num_fats: u32,
    fat_sz: u32,
    root_clus: u32,
    data_start_lba: u32,
    capacity_blocks: u32,
    fsinfo_lba: u32 = 0,
    backup_boot_lba: u32 = 0,
    total_clusters: u32 = 0,
    max_cluster: u32 = 2,

    pub fn parseStore(store: SectorStore) error{InvalidFat32Image}!?Fat32Bpb {
        const cap = store.capacityBlocks();
        var b0: sd_image.Block = undefined;
        if (!store.readBlock(0, &b0) or b0[510] != 0x55 or b0[511] != 0xAA) return null;
        var part_lba: u32 = 0;
        if (std.mem.readInt(u16, b0[11..13], .little) != 512 and b0[0] != 0xEB and b0[0] != 0xE9) {
            const plba = std.mem.readInt(u32, b0[454..458], .little);
            if ((b0[450] == 0x0B or b0[450] == 0x0C) and plba > 0 and plba < cap) {
                if (!store.readBlock(plba, &b0) or b0[510] != 0x55 or b0[511] != 0xAA) return error.InvalidFat32Image;
                part_lba = plba;
            }
        }
        const spc: u32 = b0[13];
        const rsvd: u32 = std.mem.readInt(u16, b0[14..16], .little);
        const num_fats: u32 = b0[16];
        const fat_sz: u32 = std.mem.readInt(u32, b0[36..40], .little);
        const root_clus: u32 = std.mem.readInt(u32, b0[44..48], .little);
        if (std.mem.readInt(u16, b0[11..13], .little) != 512 or spc == 0 or (spc & (spc - 1)) != 0 or spc > 128 or
            rsvd == 0 or num_fats == 0 or fat_sz == 0 or root_clus < 2) return error.InvalidFat32Image;
        const fat_blocks = std.math.mul(u32, num_fats, fat_sz) catch return error.InvalidFat32Image;
        const data_start = std.math.add(u32, part_lba, std.math.add(u32, rsvd, fat_blocks) catch return error.InvalidFat32Image) catch return error.InvalidFat32Image;
        if (data_start >= cap) return error.InvalidFat32Image;
        const fsinfo_raw: u32 = std.mem.readInt(u16, b0[48..50], .little);
        const backup_raw: u32 = std.mem.readInt(u16, b0[50..52], .little);
        const usable: u32 = @intCast(@min(@as(u64, cap - data_start) / spc, @min((@as(u64, fat_sz) * 128) -| 2, 0x0FFF_FFF5)));
        const bpb: Fat32Bpb = .{
            .part_lba = part_lba,
            .spc = spc,
            .rsvd = rsvd,
            .num_fats = num_fats,
            .fat_sz = fat_sz,
            .root_clus = root_clus,
            .data_start_lba = data_start,
            .capacity_blocks = cap,
            .fsinfo_lba = if (fsinfo_raw > 0 and fsinfo_raw < rsvd) fsinfo_raw else 0,
            .backup_boot_lba = if (backup_raw > 0 and backup_raw < rsvd) backup_raw else 0,
            .total_clusters = usable,
            .max_cluster = if (usable > 0) 1 + usable else 2,
        };
        if (bpb.clusterLba(root_clus) == null) return error.InvalidFat32Image;
        return bpb;
    }

    pub fn nextClusterStore(self: Fat32Bpb, store: SectorStore, clus: u32) ?u32 {
        if (clus < 2 or clus / 128 >= self.fat_sz) return null;
        const fat_lba = std.math.add(u32, self.part_lba, std.math.add(u32, self.rsvd, clus / 128) catch return null) catch return null;
        if (fat_lba >= self.capacity_blocks) return null;
        var blk: sd_image.Block = undefined;
        if (!store.readBlock(fat_lba, &blk)) return null;
        const raw = std.mem.readInt(u32, blk[@intCast((clus % 128) * 4)..][0..4], .little) & 0x0FFF_FFFF;
        return if (raw >= 2 and raw < 0x0FFF_FFF8) raw else null;
    }

    pub fn clusterLba(self: Fat32Bpb, clus: u32) ?u32 {
        if (clus < 2) return null;
        const base = std.math.add(u32, self.data_start_lba, std.math.mul(u32, clus - 2, self.spc) catch return null) catch return null;
        return if (base < self.capacity_blocks and self.spc <= self.capacity_blocks - base) base else null;
    }
};

pub const FatCache = struct {
    store: SectorStore,
    bpb: Fat32Bpb,
    cached_sec: ?u32 = null,
    dirty: bool = false,
    buf: sd_image.Block = @splat(0),
    next_hint: u32 = 3,
    allocated: u32 = 0,
    freed: u32 = 0,

    pub fn invalidate(self: *FatCache) void {
        self.cached_sec = null;
        self.dirty = false;
    }

    pub fn flush(self: *FatCache) !void {
        const sec = self.cached_sec orelse return;
        if (!self.dirty) return;
        for (0..self.bpb.num_fats) |copy| {
            const lba = self.bpb.part_lba + self.bpb.rsvd + @as(u32, @intCast(copy)) * self.bpb.fat_sz + sec;
            if (!self.store.writeBlock(lba, &self.buf)) return error.SdIoError;
        }
        self.dirty = false;
    }

    fn loadSector(self: *FatCache, sec: u32) !void {
        if (self.cached_sec == sec) return;
        try self.flush();
        if (sec >= self.bpb.fat_sz) return error.InvalidFat32Image;
        if (!self.store.readBlock(self.bpb.part_lba + self.bpb.rsvd + sec, &self.buf)) return error.SdIoError;
        self.cached_sec = sec;
    }

    pub fn readEntry(self: *FatCache, clus: u32) !u32 {
        try self.loadSector(clus / 128);
        return std.mem.readInt(u32, self.buf[@intCast((clus % 128) * 4)..][0..4], .little) & 0x0FFF_FFFF;
    }

    pub fn writeEntry(self: *FatCache, clus: u32, val: u32) !void {
        try self.loadSector(clus / 128);
        const off: usize = @intCast((clus % 128) * 4);
        const prev = std.mem.readInt(u32, self.buf[off..][0..4], .little);
        std.mem.writeInt(u32, self.buf[off..][0..4], (prev & 0xF000_0000) | (val & 0x0FFF_FFFF), .little);
        self.dirty = true;
    }

    pub fn allocCluster(self: *FatCache) !u32 {
        if (self.bpb.max_cluster < 2) return error.NoSpaceLeft;
        const start = if (self.next_hint >= 2 and self.next_hint <= self.bpb.max_cluster) self.next_hint else 2;
        for (0..2) |pass| {
            var c: u32 = if (pass == 0) start else 2;
            const end: u32 = if (pass == 0) self.bpb.max_cluster + 1 else start;
            while (c < end) : (c += 1) {
                if (try self.readEntry(c) == 0) {
                    try self.writeEntry(c, sd_fat.value.fat32_end_of_chain);
                    self.allocated +|= 1;
                    self.next_hint = if (c < self.bpb.max_cluster) c + 1 else 2;
                    return c;
                }
            }
        }
        return error.NoSpaceLeft;
    }

    pub fn freeChain(self: *FatCache, start_clus: u32) !void {
        var cur: u32 = start_clus;
        var guard: u32 = 0;
        while (cur >= 2 and cur <= self.bpb.max_cluster and guard <= self.bpb.total_clusters) : (guard += 1) {
            const next = try self.readEntry(cur);
            try self.writeEntry(cur, 0);
            self.freed +|= 1;
            if (next < 2 or next >= 0x0FFF_FFF8) break;
            cur = next;
        }
    }

    fn fsInfoOk(blk: *const sd_image.Block) bool {
        return std.mem.readInt(u32, blk[0..4], .little) == sd_fat.value.fsinfo_lead and
            std.mem.readInt(u32, blk[484..488], .little) == sd_fat.value.fsinfo_structure and
            std.mem.readInt(u32, blk[508..512], .little) == sd_fat.value.fsinfo_trail;
    }

    pub fn loadFsInfoHint(self: *FatCache) void {
        if (self.bpb.fsinfo_lba == 0) return;
        var blk: sd_image.Block = undefined;
        if (!self.store.readBlock(self.bpb.part_lba + self.bpb.fsinfo_lba, &blk) or !fsInfoOk(&blk)) return;
        const hint = std.mem.readInt(u32, blk[492..496], .little);
        if (hint >= 2 and hint <= self.bpb.max_cluster) self.next_hint = hint;
    }

    pub fn updateFsInfo(self: *FatCache) void {
        if (self.bpb.fsinfo_lba == 0) return;
        var blk: sd_image.Block = undefined;
        const lba = self.bpb.part_lba + self.bpb.fsinfo_lba;
        if (!self.store.readBlock(lba, &blk) or !fsInfoOk(&blk)) return;
        const prev_free = std.mem.readInt(u32, blk[488..492], .little);
        if (prev_free != 0xFFFF_FFFF) {
            const next_cnt: u64 = (@as(u64, prev_free) + self.freed) -| self.allocated;
            std.mem.writeInt(u32, blk[488..492], @intCast(@min(next_cnt, self.bpb.total_clusters)), .little);
        }
        std.mem.writeInt(u32, blk[492..496], self.next_hint, .little);
        _ = self.store.writeBlock(lba, &blk);
        if (self.bpb.backup_boot_lba > 0 and self.bpb.backup_boot_lba + 1 < self.bpb.rsvd) {
            _ = self.store.writeBlock(self.bpb.part_lba + self.bpb.backup_boot_lba + 1, &blk);
        }
    }
};

pub const SlotPos = struct { lba: u32, off: usize };

pub const DirEntryView = struct {
    short_lba: u32,
    short_off: usize,
    first_cluster: u32,
    file_size: u32,
    is_dir: bool,
    raw_short: [11]u8,
    name: []const u8,
    lfn_pos: [20]SlotPos = undefined,
    lfn_count: usize = 0,
};

pub fn scanDir(store: SectorStore, bpb: Fat32Bpb, dir_clus: u32, ctx: anytype, comptime visit: fn (@TypeOf(ctx), DirEntryView) anyerror!bool) anyerror!void {
    var lfn_slots: [20][13]u16 = undefined;
    var lfn_valid: [20]bool = @splat(false);
    var lfn_max: usize = 0;
    var lfn_pos_buf: [20]SlotPos = undefined;
    var lfn_pos_len: usize = 0;

    var cur_opt: ?u32 = dir_clus;
    var guard: usize = 0;
    while (cur_opt) |clus| : (guard += 1) {
        if (guard >= 4096) break;
        const base_lba = bpb.clusterLba(clus) orelse return error.InvalidFat32Image;
        for (0..bpb.spc) |s| {
            var blk: sd_image.Block = undefined;
            const cur_lba = base_lba + @as(u32, @intCast(s));
            if (!store.readBlock(cur_lba, &blk)) return;
            var off: usize = 0;
            while (off + 32 <= 512) : (off += 32) {
                const e = blk[off .. off + 32];
                if (e[0] == 0x00) return;
                if (e[0] == 0xE5 or (e[11] != 0x0F and (e[11] & 0x08) != 0)) {
                    lfn_max = 0;
                    lfn_valid = @splat(false);
                    lfn_pos_len = 0;
                    continue;
                }
                if (e[11] == 0x0F) {
                    const seq: usize = e[0] & 0x1F;
                    if (seq >= 1 and seq <= 20) {
                        if ((e[0] & 0x40) != 0) {
                            lfn_valid = @splat(false);
                            lfn_max = seq;
                            lfn_pos_len = 0;
                        }
                        if (lfn_pos_len < lfn_pos_buf.len) {
                            lfn_pos_buf[lfn_pos_len] = .{ .lba = cur_lba, .off = off };
                            lfn_pos_len += 1;
                        }
                        const offs = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
                        for (offs, 0..) |uoff, ci| {
                            const u = std.mem.readInt(u16, e[uoff..][0..2], .little);
                            lfn_slots[seq - 1][ci] = if (u == 0 or u == 0xFFFF) 0 else u;
                        }
                        lfn_valid[seq - 1] = true;
                    }
                    continue;
                }
                var lfn_buf: [260]u8 = undefined;
                var short_buf: [13]u8 = undefined;
                var name = decodeShortName(e[0..11], &short_buf);
                var matched_lfn_len: usize = 0;
                if (lfn_max > 0) {
                    var ok = true;
                    var ln: usize = 0;
                    for (0..lfn_max) |si| {
                        if (!lfn_valid[si]) {
                            ok = false;
                            break;
                        }
                        for (lfn_slots[si]) |cu| {
                            if (cu == 0) break;
                            const cp: u21 = if (cu >= 0xD800 and cu <= 0xDFFF) '?' else @intCast(cu);
                            var enc: [4]u8 = undefined;
                            const n = std.unicode.utf8Encode(cp, &enc) catch 0;
                            if (n > 0 and ln + n <= lfn_buf.len) {
                                @memcpy(lfn_buf[ln .. ln + n], enc[0..n]);
                                ln += n;
                            }
                        }
                    }
                    if (ok and ln > 0) {
                        name = lfn_buf[0..ln];
                        matched_lfn_len = lfn_pos_len;
                    }
                }
                const saved_pos = lfn_pos_buf;
                lfn_max = 0;
                lfn_valid = @splat(false);
                lfn_pos_len = 0;
                const hi: u32 = std.mem.readInt(u16, e[20..22], .little);
                const lo: u32 = std.mem.readInt(u16, e[26..28], .little);
                if (!try visit(ctx, .{
                    .short_lba = cur_lba,
                    .short_off = off,
                    .first_cluster = (hi << 16) | lo,
                    .file_size = std.mem.readInt(u32, e[28..32], .little),
                    .is_dir = (e[11] & 0x10) != 0,
                    .raw_short = e[0..11].*,
                    .name = name,
                    .lfn_pos = saved_pos,
                    .lfn_count = matched_lfn_len,
                })) return;
            }
        }
        cur_opt = bpb.nextClusterStore(store, clus);
    }
}

pub const FoundDirEntry = struct {
    short_lba: u32,
    short_off: usize,
    first_cluster: u32,
    file_size: u32 = 0,
    is_dir: bool,
    lfn_pos: [20]SlotPos = undefined,
    lfn_count: usize = 0,
};

pub fn findDirMatch(store: SectorStore, bpb: Fat32Bpb, dir_clus: u32, target_name: ?[]const u8, target_short: ?*const [11]u8) !?FoundDirEntry {
    const Ctx = struct { name: ?[]const u8, short: ?*const [11]u8, found: ?FoundDirEntry = null };
    var ctx: Ctx = .{ .name = target_name, .short = target_short };
    try scanDir(store, bpb, dir_clus, &ctx, struct {
        fn visit(c: *Ctx, v: DirEntryView) !bool {
            const matched = if (c.name) |n| std.ascii.eqlIgnoreCase(v.name, n) else std.mem.eql(u8, &v.raw_short, c.short.?);
            if (!matched) return true;
            c.found = .{
                .short_lba = v.short_lba,
                .short_off = v.short_off,
                .first_cluster = v.first_cluster,
                .file_size = v.file_size,
                .is_dir = v.is_dir,
                .lfn_pos = v.lfn_pos,
                .lfn_count = v.lfn_count,
            };
            return false;
        }
    }.visit);
    return ctx.found;
}

pub fn resolveFileEntry(store: SectorStore, bpb: Fat32Bpb, rel_path: []const u8) !FoundDirEntry {
    var cur_dir = bpb.root_clus;
    var it = std.mem.splitScalar(u8, rel_path, '/');
    var prev_seg = it.next() orelse return error.InvalidSdPath;
    while (it.next()) |next_seg| {
        const dir_ent = (try findDirMatch(store, bpb, cur_dir, prev_seg, null)) orelse return error.FileNotFound;
        if (!dir_ent.is_dir or dir_ent.first_cluster < 2) return error.FileNotFound;
        cur_dir = dir_ent.first_cluster;
        prev_seg = next_seg;
    }
    const found = (try findDirMatch(store, bpb, cur_dir, prev_seg, null)) orelse return error.FileNotFound;
    if (found.is_dir) return error.InvalidSdPath;
    return found;
}

pub fn readFileFromStore(allocator: std.mem.Allocator, store: SectorStore, rel_path: []const u8, max_bytes: usize) ![]u8 {
    const bpb = (try Fat32Bpb.parseStore(store)) orelse return error.FileNotFound;
    const found = try resolveFileEntry(store, bpb, rel_path);
    if (found.file_size > max_bytes) return error.SdFileTooLarge;
    const out = try allocator.alloc(u8, found.file_size);
    errdefer allocator.free(out);
    if (found.file_size == 0) return out;
    if (found.first_cluster < 2) return error.InvalidFat32Image;

    var remaining: usize = found.file_size;
    var dst_off: usize = 0;
    var cur_opt: ?u32 = found.first_cluster;
    var guard: usize = 0;
    while (remaining > 0) : (guard += 1) {
        if (guard >= 1_048_576) return error.InvalidFat32Image;
        const clus = cur_opt orelse return error.InvalidFat32Image;
        const base_lba = bpb.clusterLba(clus) orelse return error.InvalidFat32Image;
        for (0..bpb.spc) |s| {
            if (remaining == 0) break;
            var blk: sd_image.Block = undefined;
            if (!store.readBlock(base_lba + @as(u32, @intCast(s)), &blk)) return error.SdIoError;
            const take = @min(remaining, 512);
            @memcpy(out[dst_off .. dst_off + take], blk[0..take]);
            dst_off += take;
            remaining -= take;
        }
        if (remaining > 0) cur_opt = bpb.nextClusterStore(store, clus);
    }
    return out;
}

pub fn deleteFileFromStore(store: SectorStore, rel_path: []const u8) !void {
    const bpb = (try Fat32Bpb.parseStore(store)) orelse return error.FileNotFound;
    const found = try resolveFileEntry(store, bpb, rel_path);

    // Mark VFAT LFN slots and the 8.3 short entry as deleted (0xE5).
    for (found.lfn_pos[0..found.lfn_count]) |pos| {
        var blk: sd_image.Block = undefined;
        if (!store.readBlock(pos.lba, &blk)) return error.SdIoError;
        blk[pos.off] = 0xE5;
        if (!store.writeBlock(pos.lba, &blk)) return error.SdIoError;
    }
    {
        var blk: sd_image.Block = undefined;
        if (!store.readBlock(found.short_lba, &blk)) return error.SdIoError;
        blk[found.short_off] = 0xE5;
        if (!store.writeBlock(found.short_lba, &blk)) return error.SdIoError;
    }

    var fat: FatCache = .{ .store = store, .bpb = bpb };
    fat.loadFsInfoHint();
    if (found.first_cluster >= 2) try fat.freeChain(found.first_cluster);
    try fat.flush();
    fat.updateFsInfo();
    store.sync();
}

pub fn insertDirEntry(store: SectorStore, bpb: Fat32Bpb, fat: *FatCache, dir_clus: u32, name: []const u8, attr: u8, first_cluster: u32, size: u32) !void {
    const need_slots = sd_dirent.slots(name) catch return error.InvalidSdPath;
    if (need_slots == 0 or need_slots > 21) return error.InvalidSdPath;
    var tail_idx: u32 = 1;
    if (!sd_dirent.isShort(name)) {
        while (tail_idx <= sd_dirent.max_tail) : (tail_idx += 1) {
            const cand = sd_dirent.shortName(name, tail_idx);
            if (try findDirMatch(store, bpb, dir_clus, null, &cand) == null) break;
        }
        if (tail_idx > sd_dirent.max_tail) return error.NoSpaceLeft;
    }
    var entries: [21]sd_dirent.Entry = undefined;
    const count = sd_dirent.put(&entries, name, tail_idx, attr, first_cluster, size) catch return error.InvalidSdPath;

    var run: [21]SlotPos = undefined;
    var run_len: usize = 0;
    var cur_opt: ?u32 = dir_clus;
    var last_clus: u32 = dir_clus;
    var guard: usize = 0;
    while (cur_opt) |clus| : (guard += 1) {
        if (guard >= 4096) return error.NoSpaceLeft;
        last_clus = clus;
        const base_lba = bpb.clusterLba(clus) orelse return error.InvalidFat32Image;
        for (0..bpb.spc) |s| {
            var blk: sd_image.Block = undefined;
            const lba = base_lba + @as(u32, @intCast(s));
            if (!store.readBlock(lba, &blk)) return error.SdIoError;
            var off: usize = 0;
            while (off + 32 <= 512) : (off += 32) {
                if (blk[off] == 0x00 or blk[off] == 0xE5) {
                    run[run_len] = .{ .lba = lba, .off = off };
                    run_len += 1;
                    if (run_len == count) return writeDirSlots(store, run[0..count], entries[0..count]);
                } else run_len = 0;
            }
        }
        const next_c = try fat.readEntry(clus);
        cur_opt = if (next_c >= 2 and next_c < 0x0FFF_FFF8) next_c else null;
    }

    const new_clus = try fat.allocCluster();
    var dir_linked = false;
    errdefer if (!dir_linked) {
        fat.flush() catch {};
        fat.freeChain(new_clus) catch {};
        fat.flush() catch {};
    };
    const new_base = bpb.clusterLba(new_clus) orelse return error.InvalidFat32Image;
    const z: sd_image.Block = @splat(0);
    for (0..bpb.spc) |s| if (!store.writeBlock(new_base + @as(u32, @intCast(s)), &z)) return error.SdIoError;
    try fat.writeEntry(last_clus, new_clus);
    try fat.flush();
    dir_linked = true;
    for (0..bpb.spc) |s| {
        var off: usize = 0;
        while (off + 32 <= 512 and run_len < count) : (off += 32) {
            run[run_len] = .{ .lba = new_base + @as(u32, @intCast(s)), .off = off };
            run_len += 1;
        }
        if (run_len == count) break;
    }
    if (run_len < count) return error.NoSpaceLeft;
    return writeDirSlots(store, run[0..count], entries[0..count]);
}

fn writeDirSlots(store: SectorStore, positions: anytype, entries: []const sd_dirent.Entry) !void {
    var i: usize = 0;
    while (i < entries.len) {
        const lba = positions[i].lba;
        var blk: sd_image.Block = undefined;
        if (!store.readBlock(lba, &blk)) return error.SdIoError;
        while (i < entries.len and positions[i].lba == lba) : (i += 1) @memcpy(blk[positions[i].off..][0..32], &entries[i]);
        if (!store.writeBlock(lba, &blk)) return error.SdIoError;
    }
}

pub fn ensureDirCluster(store: SectorStore, bpb: Fat32Bpb, fat: *FatCache, parent_clus: u32, seg: []const u8) !u32 {
    if (try findDirMatch(store, bpb, parent_clus, seg, null)) |found| {
        if (!found.is_dir or found.first_cluster < 2) return error.InvalidSdPath;
        return found.first_cluster;
    }
    const new_clus = try fat.allocCluster();
    errdefer {
        fat.flush() catch {};
        fat.freeChain(new_clus) catch {};
        fat.flush() catch {};
    }
    const new_lba = bpb.clusterLba(new_clus) orelse return error.InvalidFat32Image;
    var blk: sd_image.Block = @splat(0);
    for (1..bpb.spc) |s| if (!store.writeBlock(new_lba + @as(u32, @intCast(s)), &blk)) return error.SdIoError;
    const dot = sd_dirent.short(".          ".*, sd_dirent.attr.directory, new_clus, 0);
    const dotdot = sd_dirent.short("..         ".*, sd_dirent.attr.directory, if (parent_clus == bpb.root_clus) 0 else parent_clus, 0);
    @memcpy(blk[0..32], &dot);
    @memcpy(blk[32..64], &dotdot);
    if (!store.writeBlock(new_lba, &blk)) return error.SdIoError;
    try insertDirEntry(store, bpb, fat, parent_clus, seg, sd_dirent.attr.directory, new_clus, 0);
    return new_clus;
}

pub fn decodeShortName(raw: *const [11]u8, out: *[13]u8) []const u8 {
    const base = std.mem.trimEnd(u8, raw[0..8], " ");
    const ext = std.mem.trimEnd(u8, raw[8..11], " ");
    @memcpy(out[0..base.len], base);
    if (ext.len == 0) return out[0..base.len];
    out[base.len] = '.';
    @memcpy(out[base.len + 1 ..][0..ext.len], ext);
    return out[0 .. base.len + 1 + ext.len];
}

pub fn walkFat32Dir(allocator: std.mem.Allocator, store: SectorStore, bpb: Fat32Bpb, dir_clus: u32, prefix: []const u8, depth: usize, list_out: *std.ArrayList(SdListItem)) anyerror!void {
    if (depth > 8) return;
    const Ctx = struct { a: std.mem.Allocator, st: SectorStore, b: Fat32Bpb, p: []const u8, d: usize, out: *std.ArrayList(SdListItem) };
    var ctx: Ctx = .{ .a = allocator, .st = store, .b = bpb, .p = prefix, .d = depth, .out = list_out };
    try scanDir(store, bpb, dir_clus, &ctx, struct {
        fn visit(c: *Ctx, v: DirEntryView) !bool {
            if (std.mem.eql(u8, v.name, ".") or std.mem.eql(u8, v.name, "..") or v.name.len == 0) return true;
            const full = if (c.p.len == 0) try c.a.dupe(u8, v.name) else try std.fmt.allocPrint(c.a, "{s}/{s}", .{ c.p, v.name });
            defer c.a.free(full);
            if (c.out.items.len < 2048) {
                const dup = try c.a.dupe(u8, full);
                errdefer c.a.free(dup);
                try c.out.append(c.a, .{ .path = dup, .size = if (v.is_dir) 0 else v.file_size, .is_dir = v.is_dir });
            }
            if (v.is_dir and v.first_cluster >= 2) try walkFat32Dir(c.a, c.st, c.b, v.first_cluster, full, c.d + 1, c.out);
            return true;
        }
    }.visit);
}

test "web_sd_fat ensureDirCluster rolls back allocated cluster when directory insertion fails" {
    const gpa = std.testing.allocator;
    var img = sd_image.Image.init(gpa);
    defer img.deinit();
    try std.testing.expect(img.resize(128 * 1024));
    const store: SectorStore = .{ .mem_rw = &img };
    try web_sd.formatStoreFat32(store, "EREADER");
    const bpb = (try Fat32Bpb.parseStore(store)) orelse return error.TestUnexpectedResult;

    // Fill the root directory cluster with non-free entries so insertDirEntry must
    // allocate a new directory cluster, and fill all remaining FAT clusters except 1
    // so ensureDirCluster allocates the last cluster and insertDirEntry hits NoSpaceLeft.
    const root_lba = bpb.clusterLba(bpb.root_clus) orelse return error.TestUnexpectedResult;
    var filled: sd_image.Block = @splat(0x20);
    for (0..16) |slot| {
        filled[slot * 32] = 'A';
        filled[slot * 32 + 11] = 0x20;
    }
    for (0..bpb.spc) |s| try std.testing.expect(store.writeBlock(root_lba + @as(u32, @intCast(s)), &filled));

    var fat: FatCache = .{ .store = store, .bpb = bpb };
    var c: u32 = 3;
    while (c < bpb.max_cluster) : (c += 1) {
        try fat.writeEntry(c, sd_fat.value.fat32_end_of_chain);
    }
    try fat.flush();

    // Only bpb.max_cluster is free; ensureDirCluster takes it, then insertDirEntry
    // cannot extend root_clus -> error.NoSpaceLeft -> errdefer must free bpb.max_cluster!
    try std.testing.expectError(
        error.NoSpaceLeft,
        ensureDirCluster(store, bpb, &fat, bpb.root_clus, "SUBDIR"),
    );
    try std.testing.expectEqual(@as(u32, 0), try fat.readEntry(bpb.max_cluster));
}
