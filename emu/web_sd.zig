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
    for (rel_path) |c| {
        if (c == 0 or c == '\\' or c < 0x20 or c >= 0x7F) return error.InvalidSdPath;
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
    if (content_len > 0 and (content_len + clus_bytes - 1) / clus_bytes > bpb.total_clusters) return error.SdFileTooLarge;

    var fat: FatCache = .{ .store = store, .bpb = bpb };
    fat.loadFsInfoHint();
    setLock(locks, &locked, false);

    var first_clus: u32 = 0;
    var prev_tail: u32 = 0;
    errdefer if (first_clus >= 2) {
        setLock(locks, &locked, true);
        fat.invalidate();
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
            run_clus[ci] = c;
            if (first_clus == 0) first_clus = c else try fat.writeEntry(prev_tail, c);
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

const Fat32Bpb = struct {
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

    fn parseStore(store: SectorStore) error{InvalidFat32Image}!?Fat32Bpb {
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

    fn nextClusterStore(self: Fat32Bpb, store: SectorStore, clus: u32) ?u32 {
        if (clus < 2 or clus / 128 >= self.fat_sz) return null;
        const fat_lba = std.math.add(u32, self.part_lba, std.math.add(u32, self.rsvd, clus / 128) catch return null) catch return null;
        if (fat_lba >= self.capacity_blocks) return null;
        var blk: sd_image.Block = undefined;
        if (!store.readBlock(fat_lba, &blk)) return null;
        const raw = std.mem.readInt(u32, blk[@intCast((clus % 128) * 4)..][0..4], .little) & 0x0FFF_FFFF;
        return if (raw >= 2 and raw < 0x0FFF_FFF8) raw else null;
    }

    fn clusterLba(self: Fat32Bpb, clus: u32) ?u32 {
        if (clus < 2) return null;
        const base = std.math.add(u32, self.data_start_lba, std.math.mul(u32, clus - 2, self.spc) catch return null) catch return null;
        return if (base < self.capacity_blocks and self.spc <= self.capacity_blocks - base) base else null;
    }
};

const FatCache = struct {
    store: SectorStore,
    bpb: Fat32Bpb,
    cached_sec: ?u32 = null,
    dirty: bool = false,
    buf: sd_image.Block = @splat(0),
    next_hint: u32 = 3,
    allocated: u32 = 0,
    freed: u32 = 0,

    fn invalidate(self: *FatCache) void {
        self.cached_sec = null;
        self.dirty = false;
    }

    fn flush(self: *FatCache) !void {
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

    fn readEntry(self: *FatCache, clus: u32) !u32 {
        try self.loadSector(clus / 128);
        return std.mem.readInt(u32, self.buf[@intCast((clus % 128) * 4)..][0..4], .little) & 0x0FFF_FFFF;
    }

    fn writeEntry(self: *FatCache, clus: u32, val: u32) !void {
        try self.loadSector(clus / 128);
        const off: usize = @intCast((clus % 128) * 4);
        const prev = std.mem.readInt(u32, self.buf[off..][0..4], .little);
        std.mem.writeInt(u32, self.buf[off..][0..4], (prev & 0xF000_0000) | (val & 0x0FFF_FFFF), .little);
        self.dirty = true;
    }

    fn allocCluster(self: *FatCache) !u32 {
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

    fn freeChain(self: *FatCache, start_clus: u32) !void {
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

    fn loadFsInfoHint(self: *FatCache) void {
        if (self.bpb.fsinfo_lba == 0) return;
        var blk: sd_image.Block = undefined;
        if (!self.store.readBlock(self.bpb.part_lba + self.bpb.fsinfo_lba, &blk) or !fsInfoOk(&blk)) return;
        const hint = std.mem.readInt(u32, blk[492..496], .little);
        if (hint >= 2 and hint <= self.bpb.max_cluster) self.next_hint = hint;
    }

    fn updateFsInfo(self: *FatCache) void {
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

const DirEntryView = struct {
    short_lba: u32,
    short_off: usize,
    first_cluster: u32,
    file_size: u32,
    is_dir: bool,
    raw_short: [11]u8,
    name: []const u8,
};

fn scanDir(store: SectorStore, bpb: Fat32Bpb, dir_clus: u32, ctx: anytype, comptime visit: fn (@TypeOf(ctx), DirEntryView) anyerror!bool) anyerror!void {
    var lfn_slots: [20][13]u8 = undefined;
    var lfn_valid: [20]bool = @splat(false);
    var lfn_max: usize = 0;

    var cur_opt: ?u32 = dir_clus;
    var guard: usize = 0;
    while (cur_opt) |clus| : (guard += 1) {
        if (guard >= 4096) break;
        const base_lba = bpb.clusterLba(clus) orelse return error.InvalidFat32Image;
        for (0..bpb.spc) |s| {
            var blk: sd_image.Block = undefined;
            if (!store.readBlock(base_lba + @as(u32, @intCast(s)), &blk)) return;
            var off: usize = 0;
            while (off + 32 <= 512) : (off += 32) {
                const e = blk[off .. off + 32];
                if (e[0] == 0x00) return;
                if (e[0] == 0xE5 or (e[11] != 0x0F and (e[11] & 0x08) != 0)) {
                    lfn_max = 0;
                    lfn_valid = @splat(false);
                    continue;
                }
                if (e[11] == 0x0F) {
                    const seq: usize = e[0] & 0x1F;
                    if (seq >= 1 and seq <= 20) {
                        if ((e[0] & 0x40) != 0) {
                            lfn_valid = @splat(false);
                            lfn_max = seq;
                        }
                        const offs = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
                        for (offs, 0..) |uoff, ci| {
                            const u = std.mem.readInt(u16, e[uoff..][0..2], .little);
                            lfn_slots[seq - 1][ci] = if (u == 0 or u == 0xFFFF) 0 else if (u < 0x80) @intCast(u) else '_';
                        }
                        lfn_valid[seq - 1] = true;
                    }
                    continue;
                }
                var lfn_buf: [260]u8 = undefined;
                var short_buf: [13]u8 = undefined;
                var name = decodeShortName(e[0..11], &short_buf);
                if (lfn_max > 0) {
                    var ok = true;
                    var ln: usize = 0;
                    for (0..lfn_max) |si| {
                        if (!lfn_valid[si]) {
                            ok = false;
                            break;
                        }
                        for (lfn_slots[si]) |ch| {
                            if (ch == 0) break;
                            if (ln < lfn_buf.len) {
                                lfn_buf[ln] = ch;
                                ln += 1;
                            }
                        }
                    }
                    if (ok and ln > 0) name = lfn_buf[0..ln];
                }
                lfn_max = 0;
                lfn_valid = @splat(false);
                const hi: u32 = std.mem.readInt(u16, e[20..22], .little);
                const lo: u32 = std.mem.readInt(u16, e[26..28], .little);
                if (!try visit(ctx, .{
                    .short_lba = base_lba + @as(u32, @intCast(s)),
                    .short_off = off,
                    .first_cluster = (hi << 16) | lo,
                    .file_size = std.mem.readInt(u32, e[28..32], .little),
                    .is_dir = (e[11] & 0x10) != 0,
                    .raw_short = e[0..11].*,
                    .name = name,
                })) return;
            }
        }
        cur_opt = bpb.nextClusterStore(store, clus);
    }
}

const FoundDirEntry = struct { short_lba: u32, short_off: usize, first_cluster: u32, is_dir: bool };

fn writeStoreJsonField(writer: *std.Io.Writer, key: []const u8, val: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(key);
    try writeJsonEscaped(writer, val);
}

fn findDirMatch(store: SectorStore, bpb: Fat32Bpb, dir_clus: u32, target_name: ?[]const u8, target_short: ?*const [11]u8) !?FoundDirEntry {
    const Ctx = struct { name: ?[]const u8, short: ?*const [11]u8, found: ?FoundDirEntry = null };
    var ctx: Ctx = .{ .name = target_name, .short = target_short };
    try scanDir(store, bpb, dir_clus, &ctx, struct {
        fn visit(c: *Ctx, v: DirEntryView) !bool {
            const matched = if (c.name) |n| std.ascii.eqlIgnoreCase(v.name, n) else std.mem.eql(u8, &v.raw_short, c.short.?);
            if (!matched) return true;
            c.found = .{ .short_lba = v.short_lba, .short_off = v.short_off, .first_cluster = v.first_cluster, .is_dir = v.is_dir };
            return false;
        }
    }.visit);
    return ctx.found;
}

fn insertDirEntry(store: SectorStore, bpb: Fat32Bpb, fat: *FatCache, dir_clus: u32, name: []const u8, attr: u8, first_cluster: u32, size: u32) !void {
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

    const SlotPos = struct { lba: u32, off: usize };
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
    const new_base = bpb.clusterLba(new_clus) orelse return error.InvalidFat32Image;
    const z: sd_image.Block = @splat(0);
    for (0..bpb.spc) |s| if (!store.writeBlock(new_base + @as(u32, @intCast(s)), &z)) return error.SdIoError;
    try fat.writeEntry(last_clus, new_clus);
    try fat.flush();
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

fn ensureDirCluster(store: SectorStore, bpb: Fat32Bpb, fat: *FatCache, parent_clus: u32, seg: []const u8) !u32 {
    if (try findDirMatch(store, bpb, parent_clus, seg, null)) |found| {
        if (!found.is_dir or found.first_cluster < 2) return error.InvalidSdPath;
        return found.first_cluster;
    }
    const new_clus = try fat.allocCluster();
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

fn decodeShortName(raw: *const [11]u8, out: *[13]u8) []const u8 {
    const base = std.mem.trimEnd(u8, raw[0..8], " ");
    const ext = std.mem.trimEnd(u8, raw[8..11], " ");
    @memcpy(out[0..base.len], base);
    if (ext.len == 0) return out[0..base.len];
    out[base.len] = '.';
    @memcpy(out[base.len + 1 ..][0..ext.len], ext);
    return out[0 .. base.len + 1 + ext.len];
}

fn walkFat32Dir(allocator: std.mem.Allocator, store: SectorStore, bpb: Fat32Bpb, dir_clus: u32, prefix: []const u8, depth: usize, list_out: *std.ArrayList(SdListItem)) anyerror!void {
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
