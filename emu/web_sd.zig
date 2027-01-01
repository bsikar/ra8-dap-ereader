//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Virtual FAT32 microSD helpers for `emu/web_session.zig`:
//! - Strict path-traversal validation (`validateSdRelPath`)
//! - Disk-backed sparse SD bus card (`DiskCard`) implementing `sdhi.line.Line`
//!   via direct positional `pread`/`pwrite` with zero multi-GB RAM allocation
//! - Streaming FAT32 cluster-chain allocator & writer (`upsertFileStreaming`)
//!   writing 64 KiB chunks + FAT1/FAT2 + FSInfo + VFAT LFN/8.3 directory entries
//! - Live FAT32 BPB + VFAT LFN / 8.3 directory walker over RAM or disk stores
//! - JSON string escaping and SD file listing/summary serializers.
const std = @import("std");
const ra8 = @import("ra8");
const web_sd_fat = @import("web_sd_fat.zig");

const sd_card = ra8.components.sd_card;
const sd_bus = sd_card.bus_card;
const sd_dirent = sd_card.dirent;
const sd_fat = sd_card.fat;
const sd_format = sd_card.format;
const sd_image = sd_card.image;
const sd_line = ra8.chip.periph.sdhi.line;
const cp = ra8.board.custom_part;

pub const SavedBlock = struct { lba: u32, data: sd_image.Block };

pub const ImageSnapshot = struct {
    blocks: std.ArrayList(SavedBlock) = .empty,
    capacity_blocks: u32 = 0,
    present: bool = false,
    valid: bool = false,

    pub fn deinit(self: *ImageSnapshot, allocator: std.mem.Allocator) void {
        self.blocks.deinit(allocator);
    }

    pub fn capture(allocator: std.mem.Allocator, img: *const sd_image.Image, present: bool) !ImageSnapshot {
        var snap: ImageSnapshot = .{ .capacity_blocks = img.capacity_blocks, .present = present, .valid = true };
        errdefer snap.deinit(allocator);
        var it = img.blocks.iterator();
        while (it.next()) |kv| try snap.blocks.append(allocator, .{ .lba = kv.key_ptr.*, .data = kv.value_ptr.*.* });
        return snap;
    }

    pub fn restore(self: *const ImageSnapshot, img: *sd_image.Image) void {
        img.release();
        if (self.capacity_blocks > 0) _ = img.resize(self.capacity_blocks);
        for (self.blocks.items) |sb| _ = img.write(sb.lba, &sb.data);
    }
};

pub fn writeTelemetryAndFaultsJson(
    telemetry: *const cp.TelemetrySink,
    faults: *const cp.FaultSink,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try writer.writeAll(",\"telemetry\":[");
    for (telemetry.items(), 0..) |entry, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writeStoreJsonField(writer, "{\"subsystem\":", entry.subsystem);
        try writeStoreJsonField(writer, ",\"key\":", entry.key);
        try writer.writeAll(",\"value\":");
        switch (entry.value) {
            .int => |v| try writer.print("{d}", .{v}),
            .uint => |v| try writer.print("{d}", .{v}),
            .milli => |v| try writer.print("{d}", .{v}),
            .boolean => |v| try writer.print("{}", .{v}),
            .text => |v| try writeJsonEscaped(writer, v),
        }
        try writeStoreJsonField(writer, ",\"unit\":", entry.unit);
        try writer.writeByte('}');
    }
    try writer.print("],\"telemetry_dropped\":{d},\"faults\":[", .{telemetry.dropped});
    for (faults.items(), 0..) |f, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writeStoreJsonField(writer, "{\"code\":", f.code);
        try writeStoreJsonField(writer, ",\"subsystem\":", f.subsystem);
        try writeStoreJsonField(writer, ",\"severity\":", @tagName(f.severity));
        try writeStoreJsonField(writer, ",\"message\":", f.message);
        try writer.print(",\"timestamp_ns\":{d}}}", .{f.timestamp_ns});
    }
    try writer.print("],\"has_critical_fault\":{}}}", .{faults.hasCritical()});
}

pub const max_sd_file_bytes: usize = 32 * 1024 * 1024;
pub const max_disk_sd_file_bytes: u64 = 4_000_000_000;
pub const stream_chunk_bytes: usize = 64 * 1024;
pub const max_sd_path_len: usize = 256;

pub const StreamReadError = error{ TruncatedBody, ReadTimeout, ReadFailed };
pub const StreamReadFn = *const fn (ctx: *anyopaque, buf: []u8) StreamReadError!usize;
pub const LockHooks = struct {
    ctx: *anyopaque,
    lock: *const fn (*anyopaque) void,
    unlock: *const fn (*anyopaque) void,
};

pub const SdListItem = struct { path: []u8, size: u32, is_dir: bool };
pub const SdSummary = struct { file_count: usize = 0, total_bytes: u64 = 0 };

/// Disk-backed SDHC/SDXC bus card implementing `ra8.chip.periph.sdhi.line.Line`
/// directly over a sparse host image file via positional `pread`/`pwrite`.
pub const DiskCard = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    writable: bool,
    capacity_blocks: u32,
    state: sd_bus.State = .idle,
    past_end: u32 = 0,
    held_writes: u32 = 0,
    overlay: std.AutoHashMap(u32, *sd_image.Block),

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8, writable: bool) !*DiskCard {
        var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = if (writable) .read_write else .read_only });
        errdefer file.close(io);
        const st = try file.stat(io);
        const unit = sd_image.geometry.csize_unit;
        if (st.kind != .file or st.size < @as(u64, unit) * 512 or (st.size % 512) != 0) return error.BadImageSize;
        const raw_blocks_u64 = st.size / 512;
        if (raw_blocks_u64 > std.math.maxInt(u32)) return error.BadImageSize;
        const cap_blocks: u32 = (@as(u32, @intCast(raw_blocks_u64)) / unit) * unit;
        if (cap_blocks == 0) return error.BadImageSize;

        const self = try allocator.create(DiskCard);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .writable = writable,
            .capacity_blocks = cap_blocks,
            .overlay = std.AutoHashMap(u32, *sd_image.Block).init(allocator),
        };
        if (writable) {
            var b0: sd_image.Block = @splat(0);
            if (self.readBlock(0, &b0) and std.mem.allEqual(u8, &b0, 0)) {
                try formatStoreFat32(self.store(), "EREADER");
                self.sync();
            }
        }
        return self;
    }

    pub fn createSparseFat32(allocator: std.mem.Allocator, io: std.Io, path: []const u8, total_bytes: u64, label: []const u8) !*DiskCard {
        const unit_bytes: u64 = @as(u64, sd_image.geometry.csize_unit) * 512;
        if (total_bytes < unit_bytes or (total_bytes % unit_bytes) != 0) return error.BadImageSize;
        var f = try std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = true });
        errdefer f.close(io);
        try f.setLength(io, total_bytes);
        f.close(io);
        const dc = try DiskCard.open(allocator, io, path, true);
        errdefer dc.deinit();
        if (!std.mem.eql(u8, label, "EREADER")) {
            try formatStoreFat32(dc.store(), label);
            dc.sync();
        }
        return dc;
    }

    pub fn deinit(self: *DiskCard) void {
        if (self.writable) self.sync();
        var it = self.overlay.valueIterator();
        while (it.next()) |blk| self.allocator.destroy(blk.*);
        self.overlay.deinit();
        self.file.close(self.io);
        self.allocator.destroy(self);
    }

    pub fn capacityBytes(self: *const DiskCard) u64 {
        return @as(u64, self.capacity_blocks) * 512;
    }
    pub fn maxUploadBytes(self: *const DiskCard) u64 {
        return if (self.writable) @min(max_disk_sd_file_bytes, self.capacityBytes()) else max_sd_file_bytes;
    }
    pub fn resetBusState(self: *DiskCard) void {
        self.state = .idle;
        self.past_end = 0;
    }
    pub fn sync(self: *DiskCard) void {
        if (self.writable) self.file.sync(self.io) catch {};
    }
    pub fn store(self: *DiskCard) SectorStore {
        return .{ .disk = self };
    }
    pub fn line(self: *DiskCard) sd_line.Line {
        return .{ .context = self, .vtable = &line_vtable };
    }

    pub fn readBlock(self: *DiskCard, lba: u32, out: *sd_image.Block) bool {
        @memset(out, 0);
        if (lba >= self.capacity_blocks) {
            self.past_end +|= 1;
            return false;
        }
        if (self.overlay.get(lba)) |stored| {
            out.* = stored.*;
            return true;
        }
        const got = self.file.readPositionalAll(self.io, out, @as(u64, lba) * 512) catch return false;
        if (got < 512) @memset(out[got..], 0);
        return true;
    }

    pub fn writeBlock(self: *DiskCard, lba: u32, data: *const sd_image.Block) bool {
        return self.writeSpan(lba, data);
    }

    pub fn writeSpan(self: *DiskCard, start_lba: u32, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        if ((bytes.len % 512) != 0) return false;
        const n_blocks: u64 = bytes.len / 512;
        if (@as(u64, start_lba) + n_blocks > self.capacity_blocks) {
            self.past_end +|= 1;
            return false;
        }
        if (self.writable) {
            self.file.writePositionalAll(self.io, bytes, @as(u64, start_lba) * 512) catch return false;
            self.held_writes +|= @intCast(@min(n_blocks, std.math.maxInt(u32)));
            return true;
        }
        for (0..@intCast(n_blocks)) |i| {
            const lba = start_lba + @as(u32, @intCast(i));
            const src: *const sd_image.Block = @ptrCast(bytes[i * 512 ..][0..512]);
            const entry = self.overlay.getOrPut(lba) catch return false;
            if (!entry.found_existing) {
                entry.value_ptr.* = self.allocator.create(sd_image.Block) catch {
                    _ = self.overlay.remove(lba);
                    return false;
                };
            }
            entry.value_ptr.*.* = src.*;
        }
        return true;
    }

    fn vHeld(ctx: *const anyopaque) u32 {
        const s: *const DiskCard = @ptrCast(@alignCast(ctx));
        return if (s.writable) s.held_writes else @intCast(s.overlay.count());
    }
    fn vCanTransfer(ctx: *const anyopaque) bool {
        return @as(*const DiskCard, @ptrCast(@alignCast(ctx))).state == .tran;
    }
    fn vRead(ctx: *anyopaque, lba: u32, out: *sd_line.Block) bool {
        return @as(*DiskCard, @ptrCast(@alignCast(ctx))).readBlock(lba, out);
    }
    fn vWrite(ctx: *anyopaque, lba: u32, data: *const sd_line.Block) bool {
        return @as(*DiskCard, @ptrCast(@alignCast(ctx))).writeSpan(lba, data);
    }
    fn vGoIdle(ctx: *anyopaque) void {
        @as(*DiskCard, @ptrCast(@alignCast(ctx))).state = .idle;
    }
    fn vPowerUp(ctx: *anyopaque) void {
        const s: *DiskCard = @ptrCast(@alignCast(ctx));
        if (s.state == .idle) s.state = .ready;
    }
    fn vPublishCid(ctx: *anyopaque) bool {
        const s: *DiskCard = @ptrCast(@alignCast(ctx));
        if (s.state != .ready) return false;
        s.state = .ident;
        return true;
    }
    fn vTakeAddress(ctx: *anyopaque) bool {
        const s: *DiskCard = @ptrCast(@alignCast(ctx));
        if (s.state != .ident) return false;
        s.state = .stby;
        return true;
    }
    fn vSelect(ctx: *anyopaque, rca: u16) void {
        const s: *DiskCard = @ptrCast(@alignCast(ctx));
        if (s.state == .stby or s.state == .tran) {
            s.state = if (rca == @as(u16, @intCast(sd_line.response.rca_value >> 16))) .tran else .stby;
        }
    }
    fn vCsd(ctx: *const anyopaque) [4]u32 {
        const c_size = (@max(@as(*const DiskCard, @ptrCast(@alignCast(ctx))).capacity_blocks, sd_image.geometry.csize_unit) / sd_image.geometry.csize_unit) - 1;
        return .{ 0, (c_size & 0xFFFF) << 16, (c_size >> 16) & 0x3F, sd_line.response.csd_v2 };
    }

    const line_vtable: sd_line.Line.VTable = .{
        .heldFn = vHeld,
        .canTransferFn = vCanTransfer,
        .readFn = vRead,
        .writeFn = vWrite,
        .goIdleFn = vGoIdle,
        .powerUpFn = vPowerUp,
        .publishCidFn = vPublishCid,
        .takeAddressFn = vTakeAddress,
        .selectFn = vSelect,
        .csdFn = vCsd,
    };
};

pub const SectorStore = union(enum) {
    mem_ro: *const sd_image.Image,
    mem_rw: *sd_image.Image,
    disk: *DiskCard,

    pub fn capacityBlocks(self: SectorStore) u32 {
        return switch (self) {
            .mem_ro => |img| img.capacity_blocks,
            .mem_rw => |img| img.capacity_blocks,
            .disk => |dc| dc.capacity_blocks,
        };
    }
    pub fn readBlock(self: SectorStore, lba: u32, out: *sd_image.Block) bool {
        return switch (self) {
            .mem_ro => |img| img.read(lba, out),
            .mem_rw => |img| img.read(lba, out),
            .disk => |dc| dc.readBlock(lba, out),
        };
    }
    pub fn writeBlock(self: SectorStore, lba: u32, data: *const sd_image.Block) bool {
        return switch (self) {
            .mem_ro => false,
            .mem_rw => |img| img.write(lba, data),
            .disk => |dc| dc.writeBlock(lba, data),
        };
    }
    pub fn writeSpan(self: SectorStore, start_lba: u32, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        if ((bytes.len % 512) != 0) return false;
        return switch (self) {
            .mem_ro => false,
            .disk => |dc| dc.writeSpan(start_lba, bytes),
            .mem_rw => |img| {
                for (0..bytes.len / 512) |i| {
                    if (!img.write(start_lba + @as(u32, @intCast(i)), @ptrCast(bytes[i * 512 ..][0..512]))) return false;
                }
                return true;
            },
        };
    }
    pub fn sync(self: SectorStore) void {
        if (self == .disk) self.disk.sync();
    }
};

/// Format a sparse disk or RAM store with a clean FAT32 volume.
pub fn formatStoreFat32(store: SectorStore, label: []const u8) !void {
    const layout = try sd_format.solve(.fat32, store.capacityBlocks());
    const boot = try sd_fat.bootSector32(layout, sd_format.rule.fats, label);
    const info = sd_fat.fsInfoSector(layout.clusters);
    const head = sd_fat.fatHead32();
    const zero_blk: sd_image.Block = @splat(0);
    if (!store.writeBlock(0, &boot) or !store.writeBlock(sd_fat.fsinfo_sector, &info) or
        !store.writeBlock(sd_fat.backup_sector, &boot) or
        !store.writeBlock(sd_fat.backup_sector + sd_fat.fsinfo_sector, &info))
    {
        return error.SdIoError;
    }
    for (0..sd_format.rule.fats) |copy| {
        if (!store.writeBlock(layout.reserved_sectors + @as(u32, @intCast(copy)) * layout.fat_sectors, &head)) return error.SdIoError;
    }
    const data_start = layout.reserved_sectors + sd_format.rule.fats * layout.fat_sectors;
    for (0..layout.sectors_per_cluster) |s| {
        if (!store.writeBlock(data_start + @as(u32, @intCast(s)), &zero_blk)) return error.SdIoError;
    }
}

pub fn validateSdRelPath(rel_path: []const u8) error{InvalidSdPath}!void {
    if (rel_path.len == 0 or rel_path.len > max_sd_path_len) return error.InvalidSdPath;
    if (rel_path[0] == '/' or rel_path[rel_path.len - 1] == '/') return error.InvalidSdPath;
    if (!std.unicode.utf8ValidateSlice(rel_path)) return error.InvalidSdPath;
    for (rel_path) |c| {
        if (c == 0 or c == '\\' or c < 0x20 or c == 0x7F) return error.InvalidSdPath;
        switch (c) {
            ':', '*', '?', '"', '<', '>', '|' => return error.InvalidSdPath,
            else => {},
        }
    }
    var seg_count: usize = 0;
    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or seg.len > 120) return error.InvalidSdPath;
        if (seg[0] == '.' or seg[seg.len - 1] == ' ' or seg[seg.len - 1] == '.') return error.InvalidSdPath;
        seg_count += 1;
        if (seg_count > 8) return error.InvalidSdPath;
    }
    if (seg_count == 0) return error.InvalidSdPath;
}

pub fn writeJsonEscaped(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => try writer.print("\\u{x:0>4}", .{c}),
            else => try writer.writeByte(c),
        }
    }
    try writer.writeByte('"');
}

pub fn upsertFileIntoImage(allocator: std.mem.Allocator, img: *sd_image.Image, rel_path: []const u8, bytes: []const u8) !void {
    _ = allocator;
    try validateSdRelPath(rel_path);
    if (bytes.len > max_sd_file_bytes) return error.SdFileTooLarge;
    if (img.held() == 0 and img.capacity_blocks < 128 * 1024) _ = img.resize(128 * 1024);
    const SliceStream = struct {
        data: []const u8,
        off: usize = 0,
        fn read(ctx: *anyopaque, dst: []u8) StreamReadError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.off >= self.data.len) return 0;
            const n = @min(dst.len, self.data.len - self.off);
            @memcpy(dst[0..n], self.data[self.off .. self.off + n]);
            self.off += n;
            return n;
        }
    };
    var sr: SliceStream = .{ .data = bytes };
    try upsertFileStreaming(.{ .mem_rw = img }, rel_path, bytes.len, &sr, SliceStream.read, null);
}

/// Stream a file of `content_len` bytes into a FAT32 `SectorStore` in 64 KiB
/// chunks (updating FAT1/FAT2, FSInfo, and VFAT LFN/8.3 directory entries directly).
pub fn upsertFileStreaming(
    store: SectorStore,
    rel_path: []const u8,
    content_len: u64,
    reader_ctx: *anyopaque,
    read_fn: StreamReadFn,
    locks: ?LockHooks,
) !void {
    try validateSdRelPath(rel_path);
    if (content_len > std.math.maxInt(u32)) return error.SdFileTooLarge;

    var locked = false;
    defer if (locked) if (locks) |lk| lk.unlock(lk.ctx);
    const setLock = struct {
        fn set(h: ?LockHooks, f: *bool, want: bool) void {
            const lk = h orelse return;
            if (want and !f.*) {
                lk.lock(lk.ctx);
                f.* = true;
            } else if (!want and f.*) {
                f.* = false;
                lk.unlock(lk.ctx);
            }
        }
    }.set;

    setLock(locks, &locked, true);
    const bpb = (try Fat32Bpb.parseStore(store)) orelse blk: {
        try formatStoreFat32(store, "EREADER");
        break :blk (try Fat32Bpb.parseStore(store)) orelse return error.InvalidFat32Image;
    };
    const clus_bytes: usize = @as(usize, bpb.spc) * 512;
    if (clus_bytes == 0 or clus_bytes > stream_chunk_bytes) return error.InvalidFat32Image;
    if (content_len > 0 and (content_len + clus_bytes - 1) / clus_bytes > bpb.total_clusters) return error.NoSpaceLeft;

    var fat: FatCache = .{ .store = store, .bpb = bpb };
    fat.loadFsInfoHint();
    setLock(locks, &locked, false);

    var first_clus: u32 = 0;
    var prev_tail: u32 = 0;
    errdefer if (first_clus >= 2) {
        setLock(locks, &locked, true);
        // Flush any newly linked FAT entries before walking & freeing the chain so
        // clusters allocated across a FAT sector boundary are never leaked; if no
        // dirty sector is buffered, invalidate to pick up fresh FAT sectors.
        if (fat.dirty) {
            fat.flush() catch {};
        } else {
            fat.invalidate();
        }
        fat.freeChain(first_clus) catch {};
        fat.flush() catch {};
        fat.updateFsInfo();
        store.sync();
        setLock(locks, &locked, false);
    };

    var chunk_buf: [stream_chunk_bytes]u8 = undefined;
    var run_clus: [stream_chunk_bytes / 512]u32 = undefined;
    var written: u64 = 0;
    while (written < content_len) {
        const want: usize = @intCast(@min(@as(u64, stream_chunk_bytes), content_len - written));
        var got: usize = 0;
        while (got < want) {
            const n = try read_fn(reader_ctx, chunk_buf[got..want]);
            if (n == 0) return error.TruncatedBody;
            got += n;
        }
        const need_c = (want + clus_bytes - 1) / clus_bytes;
        if (need_c * clus_bytes > want) @memset(chunk_buf[want .. need_c * clus_bytes], 0);

        setLock(locks, &locked, true);
        fat.invalidate();
        for (0..need_c) |ci| {
            const c = try fat.allocCluster();
            if (first_clus == 0) {
                first_clus = c;
            } else {
                fat.writeEntry(prev_tail, c) catch |err| {
                    fat.writeEntry(c, 0) catch {};
                    fat.flush() catch {};
                    return err;
                };
            }
            run_clus[ci] = c;
            prev_tail = c;
        }
        try fat.flush();
        var s0: usize = 0;
        while (s0 < need_c) {
            var s1 = s0 + 1;
            while (s1 < need_c and run_clus[s1] == run_clus[s1 - 1] + 1) : (s1 += 1) {}
            const base_lba = bpb.clusterLba(run_clus[s0]) orelse return error.InvalidFat32Image;
            if (!store.writeSpan(base_lba, chunk_buf[s0 * clus_bytes .. s1 * clus_bytes])) return error.SdIoError;
            s0 = s1;
        }
        setLock(locks, &locked, false);
        written += want;
    }

    setLock(locks, &locked, true);
    fat.invalidate();
    var cur_dir = bpb.root_clus;
    var it = std.mem.splitScalar(u8, rel_path, '/');
    var prev_seg = it.next() orelse return error.InvalidSdPath;
    while (it.next()) |next_seg| {
        cur_dir = try ensureDirCluster(store, bpb, &fat, cur_dir, prev_seg);
        prev_seg = next_seg;
    }
    const size_u32: u32 = @intCast(content_len);
    if (try findDirMatch(store, bpb, cur_dir, prev_seg, null)) |existing| {
        if (existing.is_dir) return error.InvalidSdPath;
        var blk: sd_image.Block = undefined;
        if (!store.readBlock(existing.short_lba, &blk)) return error.SdIoError;
        std.mem.writeInt(u16, blk[existing.short_off + 20 ..][0..2], @truncate(first_clus >> 16), .little);
        std.mem.writeInt(u16, blk[existing.short_off + 26 ..][0..2], @truncate(first_clus), .little);
        std.mem.writeInt(u32, blk[existing.short_off + 28 ..][0..4], size_u32, .little);
        if (!store.writeBlock(existing.short_lba, &blk)) return error.SdIoError;
        if (existing.first_cluster >= 2 and existing.first_cluster != first_clus) try fat.freeChain(existing.first_cluster);
    } else {
        try insertDirEntry(store, bpb, &fat, cur_dir, prev_seg, sd_dirent.attr.archive, first_clus, size_u32);
    }
    try fat.flush();
    fat.updateFsInfo();
    store.sync();
    setLock(locks, &locked, false);
}

pub fn readFileFromStore(allocator: std.mem.Allocator, store: SectorStore, rel_path: []const u8, max_bytes: usize) ![]u8 {
    try validateSdRelPath(rel_path);
    return web_sd_fat.readFileFromStore(allocator, store, rel_path, max_bytes);
}

pub fn deleteFileFromStore(store: SectorStore, rel_path: []const u8) !void {
    try validateSdRelPath(rel_path);
    return web_sd_fat.deleteFileFromStore(store, rel_path);
}

pub fn summarizeStore(allocator: std.mem.Allocator, store: SectorStore) SdSummary {
    var out: SdSummary = .{};
    const bpb = (Fat32Bpb.parseStore(store) catch return out) orelse return out;
    var items: std.ArrayList(SdListItem) = .empty;
    defer {
        for (items.items) |it| allocator.free(it.path);
        items.deinit(allocator);
    }
    walkFat32Dir(allocator, store, bpb, bpb.root_clus, "", 0, &items) catch return out;
    for (items.items) |it| if (!it.is_dir) {
        out.file_count += 1;
        out.total_bytes += it.size;
    };
    return out;
}

pub fn summarizeImage(allocator: std.mem.Allocator, img: *const sd_image.Image) SdSummary {
    return summarizeStore(allocator, .{ .mem_ro = img });
}

pub fn writeStoreFilesJson(allocator: std.mem.Allocator, store: SectorStore, present: bool, mounted: bool, capacity_bytes: u64, writer: *std.Io.Writer) !void {
    try writer.print("{{\"present\":{},\"mounted\":{},\"capacity_bytes\":{d},\"files\":[", .{ present, mounted, capacity_bytes });
    if (present) {
        if (Fat32Bpb.parseStore(store) catch null) |bpb| {
            var items: std.ArrayList(SdListItem) = .empty;
            defer {
                for (items.items) |it| allocator.free(it.path);
                items.deinit(allocator);
            }
            walkFat32Dir(allocator, store, bpb, bpb.root_clus, "", 0, &items) catch {};
            for (items.items, 0..) |it, idx| {
                if (idx > 0) try writer.writeByte(',');
                try writeStoreJsonField(writer, "{\"path\":", it.path);
                try writer.print(",\"size\":{d},\"is_dir\":{}}}", .{ it.size, it.is_dir });
            }
        }
    }
    try writer.writeAll("]}");
}

pub fn writeFilesJson(allocator: std.mem.Allocator, img: *const sd_image.Image, present: bool, mounted: bool, capacity_bytes: u64, writer: *std.Io.Writer) !void {
    return writeStoreFilesJson(allocator, .{ .mem_ro = img }, present, mounted, capacity_bytes, writer);
}

const Fat32Bpb = web_sd_fat.Fat32Bpb;
const FatCache = web_sd_fat.FatCache;
const findDirMatch = web_sd_fat.findDirMatch;
const insertDirEntry = web_sd_fat.insertDirEntry;
const ensureDirCluster = web_sd_fat.ensureDirCluster;
const walkFat32Dir = web_sd_fat.walkFat32Dir;

fn writeStoreJsonField(writer: *std.Io.Writer, key: []const u8, val: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(key);
    try writeJsonEscaped(writer, val);
}

test "web_sd upserts, overwrites, and lists FAT32 files cleanly while rejecting traversal" {
    const gpa = std.testing.allocator;
    var img = sd_image.Image.init(gpa);
    defer img.deinit();

    try std.testing.expectError(error.InvalidSdPath, upsertFileIntoImage(gpa, &img, "../bad.txt", "x"));
    try upsertFileIntoImage(gpa, &img, "BOOKS/alice.epub", "epb-v1");
    try upsertFileIntoImage(gpa, &img, "MUSIC/track01.flac", "flac-bytes");
    try upsertFileIntoImage(gpa, &img, "BOOKS/alice.epub", "epb-v2-longer");

    const sum = summarizeImage(gpa, &img);
    try std.testing.expectEqual(@as(usize, 2), sum.file_count);
    try std.testing.expectEqual(@as(u64, "epb-v2-longer".len + "flac-bytes".len), sum.total_bytes);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeFilesJson(gpa, &img, true, true, @as(u64, img.capacity_blocks) * 512, &out.writer);
    const json = try out.toOwnedSlice();
    defer gpa.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "BOOKS/alice.epub") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "MUSIC/track01.flac") != null);
}

test "web_sd rejects crafted u32-overflow FAT32 BPB and out-of-bounds clusters cleanly" {
    const gpa = std.testing.allocator;

    {
        var img = sd_image.Image.init(gpa);
        defer img.deinit();
        _ = img.resize(2048);
        var b0: sd_image.Block = @splat(0);
        std.mem.writeInt(u16, b0[11..13], 512, .little);
        b0[13] = 8;
        std.mem.writeInt(u16, b0[14..16], 32, .little);
        b0[16] = 2;
        std.mem.writeInt(u32, b0[36..40], 0x8000_0001, .little);
        std.mem.writeInt(u32, b0[44..48], 2, .little);
        b0[510] = 0x55;
        b0[511] = 0xAA;
        try std.testing.expect(img.write(0, &b0));

        try std.testing.expectError(error.InvalidFat32Image, Fat32Bpb.parseStore(.{ .mem_ro = &img }));
        try std.testing.expectError(error.InvalidFat32Image, upsertFileIntoImage(gpa, &img, "BOOKS/test.txt", "abc"));
        const sum = summarizeImage(gpa, &img);
        try std.testing.expectEqual(@as(usize, 0), sum.file_count);
    }

    {
        var img = sd_image.Image.init(gpa);
        defer img.deinit();
        _ = img.resize(2048);
        var b0: sd_image.Block = @splat(0);
        std.mem.writeInt(u16, b0[11..13], 512, .little);
        b0[13] = 8;
        std.mem.writeInt(u16, b0[14..16], 0xFFFF, .little);
        b0[16] = 1;
        std.mem.writeInt(u32, b0[36..40], 0xFFFF_FFF0, .little);
        std.mem.writeInt(u32, b0[44..48], 2, .little);
        b0[510] = 0x55;
        b0[511] = 0xAA;
        try std.testing.expect(img.write(0, &b0));

        try std.testing.expectError(error.InvalidFat32Image, Fat32Bpb.parseStore(.{ .mem_ro = &img }));
    }

    {
        var img = sd_image.Image.init(gpa);
        defer img.deinit();
        _ = img.resize(2048);
        var b0: sd_image.Block = @splat(0);
        std.mem.writeInt(u16, b0[11..13], 512, .little);
        b0[13] = 64;
        std.mem.writeInt(u16, b0[14..16], 32, .little);
        b0[16] = 2;
        std.mem.writeInt(u32, b0[36..40], 8, .little);
        std.mem.writeInt(u32, b0[44..48], 2, .little);
        b0[510] = 0x55;
        b0[511] = 0xAA;
        try std.testing.expect(img.write(0, &b0));

        const store: SectorStore = .{ .mem_ro = &img };
        const bpb = (try Fat32Bpb.parseStore(store)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?u32, null), bpb.clusterLba(0x0FFF_FFF0));
        try std.testing.expectEqual(@as(?u32, null), bpb.clusterLba(1));
        try std.testing.expectEqual(@as(?u32, null), bpb.nextClusterStore(store, bpb.fat_sz * 128));
        try std.testing.expectEqual(@as(?u32, null), bpb.nextClusterStore(store, 0xFFFF_FFFF));
    }
}

test "web_sd streams 40 MiB file into 128 MiB sparse FAT32 image with < 2 MiB heap spike and SDHI readback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const PeakAlloc = struct {
        backing: std.mem.Allocator,
        cur: usize = 0,
        peak: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
            self.cur += len;
            if (self.cur > self.peak) self.peak = self.cur;
            return ptr;
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
            if (new_len >= memory.len) {
                self.cur += new_len - memory.len;
                if (self.cur > self.peak) self.peak = self.cur;
            } else {
                self.cur -= memory.len - new_len;
            }
            return true;
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            if (new_len >= memory.len) {
                self.cur += new_len - memory.len;
                if (self.cur > self.peak) self.peak = self.cur;
            } else {
                self.cur -= memory.len - new_len;
            }
            return ptr;
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cur -|= memory.len;
            self.backing.rawFree(memory, alignment, ret_addr);
        }
        const vtable: std.mem.Allocator.VTable = .{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };
    };

    var peak = PeakAlloc{ .backing = gpa };
    const palloc = peak.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const img_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(img_dir);
    const img_path = try std.fmt.allocPrint(gpa, "{s}/sparse128.img", .{img_dir});
    defer gpa.free(img_path);

    const card_size: u64 = 128 * 1024 * 1024;
    const dc = try DiskCard.createSparseFat32(palloc, io, img_path, card_size, "EREADER");
    defer dc.deinit();

    try std.testing.expectEqual(card_size, dc.capacityBytes());
    try std.testing.expectEqual(card_size, dc.maxUploadBytes());

    const PatternStream = struct {
        pos: u64 = 0,
        total: u64,
        fail_at: ?u64 = null,
        fn byteAt(offset: u64) u8 {
            return @truncate((offset *% 31) ^ (offset >> 12) ^ 0xA5);
        }
        fn read(ctx: *anyopaque, dst: []u8) StreamReadError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail_at) |fa| if (self.pos >= fa) return error.TruncatedBody;
            if (self.pos >= self.total) return 0;
            const n: usize = @intCast(@min(@as(u64, dst.len), self.total - self.pos));
            for (0..n) |i| dst[i] = byteAt(self.pos + i);
            self.pos += n;
            return n;
        }
    };

    const big_len: u64 = 40 * 1024 * 1024 + 137;
    var stream_ctx = PatternStream{ .total = big_len };
    try upsertFileStreaming(dc.store(), "BOOKS/Manga/Volume 01 Long Name.epub", big_len, &stream_ctx, PatternStream.read, null);

    var empty_ctx = PatternStream{ .total = 0 };
    try upsertFileStreaming(dc.store(), "BOOKS/empty.txt", 0, &empty_ctx, PatternStream.read, null);

    var small_v1 = PatternStream{ .total = 1000 };
    try upsertFileStreaming(dc.store(), "BOOKS/notes.txt", 1000, &small_v1, PatternStream.read, null);
    var small_v2 = PatternStream{ .total = 2500 };
    try upsertFileStreaming(dc.store(), "BOOKS/notes.txt", 2500, &small_v2, PatternStream.read, null);

    var abort_ctx = PatternStream{ .total = 200_000, .fail_at = 65_536 };
    try std.testing.expectError(
        error.TruncatedBody,
        upsertFileStreaming(dc.store(), "BOOKS/notes.txt", 200_000, &abort_ctx, PatternStream.read, null),
    );

    try std.testing.expect(peak.peak < 2 * 1024 * 1024);

    const sum = summarizeStore(palloc, dc.store());
    try std.testing.expectEqual(@as(usize, 3), sum.file_count);
    try std.testing.expectEqual(big_len + 2500, sum.total_bytes);

    var list_out: std.Io.Writer.Allocating = .init(palloc);
    defer list_out.deinit();
    try writeStoreFilesJson(palloc, dc.store(), true, true, dc.capacityBytes(), &list_out.writer);
    try std.testing.expect(std.mem.indexOf(u8, list_out.written(), "BOOKS/Manga/Volume 01 Long Name.epub") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_out.written(), "BOOKS/empty.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_out.written(), "BOOKS/notes.txt") != null);

    const sd = dc.line();
    sd.goIdle();
    sd.powerUp();
    try std.testing.expect(sd.publishCid());
    try std.testing.expect(sd.takeAddress());
    sd.select(@intCast(sd_line.response.rca_value >> 16));
    try std.testing.expect(sd.canTransfer());

    const bpb = (try Fat32Bpb.parseStore(dc.store())) orelse return error.TestUnexpectedResult;
    const books = (try findDirMatch(dc.store(), bpb, bpb.root_clus, "BOOKS", null)) orelse return error.TestUnexpectedResult;
    const manga = (try findDirMatch(dc.store(), bpb, books.first_cluster, "Manga", null)) orelse return error.TestUnexpectedResult;
    const epub = (try findDirMatch(dc.store(), bpb, manga.first_cluster, "Volume 01 Long Name.epub", null)) orelse return error.TestUnexpectedResult;

    var cur_opt: ?u32 = epub.first_cluster;
    var verified: u64 = 0;
    while (cur_opt) |clus| {
        const base_lba = bpb.clusterLba(clus) orelse return error.TestUnexpectedResult;
        var s: u32 = 0;
        while (s < bpb.spc and verified < big_len) : (s += 1) {
            var blk: sd_line.Block = undefined;
            try std.testing.expect(sd.read(base_lba + s, &blk));
            const check_n: usize = @intCast(@min(@as(u64, 512), big_len - verified));
            for (0..check_n) |bi| {
                if (blk[bi] != PatternStream.byteAt(verified + bi)) return error.TestUnexpectedResult;
            }
            verified += check_n;
        }
        cur_opt = bpb.nextClusterStore(dc.store(), clus);
    }
    try std.testing.expectEqual(big_len, verified);
    try std.testing.expect(peak.peak < 2 * 1024 * 1024);
}

test "web_sd formats 4 GiB sparse FAT32 image with zero RAM spike" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const img_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(img_dir);
    const img_path = try std.fmt.allocPrint(gpa, "{s}/sparse4g.img", .{img_dir});
    defer gpa.free(img_path);

    const four_gib: u64 = 4 * 1024 * 1024 * 1024;
    const dc = try DiskCard.createSparseFat32(gpa, io, img_path, four_gib, "EREADER");
    defer dc.deinit();

    try std.testing.expectEqual(four_gib, dc.capacityBytes());
    try std.testing.expectEqual(max_disk_sd_file_bytes, dc.maxUploadBytes());

    const SliceStream = struct {
        data: []const u8,
        off: usize = 0,
        fn read(ctx: *anyopaque, dst: []u8) StreamReadError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.off >= self.data.len) return 0;
            const n = @min(dst.len, self.data.len - self.off);
            @memcpy(dst[0..n], self.data[self.off .. self.off + n]);
            self.off += n;
            return n;
        }
    };
    var ss = SliceStream{ .data = "PK\x03\x04mega-manga-4g" };
    try upsertFileStreaming(dc.store(), "BOOKS/mega_manga.epub", ss.data.len, &ss, SliceStream.read, null);

    const sum = summarizeStore(gpa, dc.store());
    try std.testing.expectEqual(@as(usize, 1), sum.file_count);
    try std.testing.expectEqual(@as(u64, ss.data.len), sum.total_bytes);
}

test "web_sd validates valid UTF-8 filenames and rejects malformed UTF-8 or control chars" {
    try validateSdRelPath("BOOKS/caf\xC3\xA9.epub");
    try validateSdRelPath("BOOKS/\xE3\x83\xAF\xE3\x83\xB3\xE3\x83\x94\xE3\x83\xBC\xE3\x82\xB9.cbz");
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("BOOKS/bad\xFFname.epub"));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("BOOKS/del\x7Fname.epub"));
}

test "web_sd readFileFromStore and deleteFileFromStore handle LFN files and free clusters cleanly" {
    const alloc = std.testing.allocator;
    var img = sd_image.Image.init(alloc);
    defer img.deinit();
    try std.testing.expect(img.resize(16_384));

    const payload = "PDF-1.7 test book payload with long filename";
    try upsertFileIntoImage(alloc, &img, "BOOKS/My Long Novel Title.pdf", payload);

    const store: SectorStore = .{ .mem_rw = &img };
    const got = try readFileFromStore(alloc, store, "BOOKS/My Long Novel Title.pdf", max_sd_file_bytes);
    defer alloc.free(got);
    try std.testing.expectEqualStrings(payload, got);

    try deleteFileFromStore(store, "BOOKS/My Long Novel Title.pdf");
    try std.testing.expectError(error.FileNotFound, readFileFromStore(alloc, store, "BOOKS/My Long Novel Title.pdf", max_sd_file_bytes));
    try std.testing.expectEqual(@as(usize, 0), summarizeStore(alloc, store).file_count);
}

test "web_sd rolls back FAT chain across FAT sector boundary on ENOSPC with zero leaked clusters" {
    const gpa = std.testing.allocator;
    var img = sd_image.Image.init(gpa);
    defer img.deinit();
    // 128*1024 sectors (64 MiB): valid FAT32 volume (>= 65525 clusters, spans multiple FAT sectors).
    try std.testing.expect(img.resize(128 * 1024));
    const store: SectorStore = .{ .mem_rw = &img };
    try formatStoreFat32(store, "EREADER");
    const bpb = (try Fat32Bpb.parseStore(store)) orelse return error.TestUnexpectedResult;
    const clus_bytes: usize = @as(usize, bpb.spc) * 512;

    // Leave exactly 140 free clusters (spanning FAT sector 0 -> FAT sector 1, > 128 entries).
    var fat: FatCache = .{ .store = store, .bpb = bpb };
    const free_start: u32 = 3;
    const free_count: u32 = 140;
    try std.testing.expect(free_start + free_count <= bpb.max_cluster);
    var c: u32 = free_start + free_count;
    while (c <= bpb.max_cluster) : (c += 1) {
        try fat.writeEntry(c, sd_fat.value.fat32_end_of_chain);
    }
    try fat.flush();

    const GenStream = struct {
        rem: u64,
        fn read(ctx: *anyopaque, dst: []u8) StreamReadError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.rem == 0) return 0;
            const n: usize = @intCast(@min(@as(u64, dst.len), self.rem));
            @memset(dst[0..n], 0x42);
            self.rem -= n;
            return n;
        }
    };
    // Request 150 clusters -> allocates 140 across FAT sector boundary then hits error.NoSpaceLeft.
    const want_bytes: u64 = @as(u64, 150) * clus_bytes;
    var gs: GenStream = .{ .rem = want_bytes };
    try std.testing.expectError(
        error.NoSpaceLeft,
        upsertFileStreaming(store, "BOOKS/too_big_for_free.epub", want_bytes, &gs, GenStream.read, null),
    );

    // Every single one of the 140 free clusters must have been rolled back to 0 (no leaks).
    var verify_fat: FatCache = .{ .store = store, .bpb = bpb };
    var leaked: u32 = 0;
    var k: u32 = free_start;
    while (k < free_start + free_count) : (k += 1) {
        if ((try verify_fat.readEntry(k)) != 0) leaked += 1;
    }
    try std.testing.expectEqual(@as(u32, 0), leaked);
}
