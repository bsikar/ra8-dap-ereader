//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Virtual FAT32 microSD helpers for `emu/web_session.zig`:
//! - Strict path-traversal validation (`validateSdRelPath`)
//! - Live FAT32 BPB + VFAT LFN / 8.3 directory walker over `ra8.components.sd_card.image.Image`
//! - Pure in-memory directory tree (`MemNode` / `MemFolder`) for rebuilding FAT32
//!   images via `ra8.components.sd_card.mkimage.build` while preserving firmware-written
//!   `/STATE/*` and `/DCIM/*` artifacts
//! - JSON string escaping and SD file listing/summary serializers.
const std = @import("std");
const ra8 = @import("ra8");

const sd_image = ra8.components.sd_card.image;
const sd_mkimage = ra8.components.sd_card.mkimage;
const cp = ra8.board.custom_part;

pub const SavedBlock = struct {
    lba: u32,
    data: sd_image.Block,
};

pub const ImageSnapshot = struct {
    blocks: std.ArrayList(SavedBlock) = .empty,
    capacity_blocks: u32 = 0,
    present: bool = false,
    valid: bool = false,

    pub fn deinit(self: *ImageSnapshot, allocator: std.mem.Allocator) void {
        self.blocks.deinit(allocator);
    }

    pub fn capture(allocator: std.mem.Allocator, img: *const sd_image.Image, present: bool) !ImageSnapshot {
        var snap: ImageSnapshot = .{
            .capacity_blocks = img.capacity_blocks,
            .present = present,
            .valid = true,
        };
        errdefer snap.deinit(allocator);
        var it = img.blocks.iterator();
        while (it.next()) |kv| {
            try snap.blocks.append(allocator, .{ .lba = kv.key_ptr.*, .data = kv.value_ptr.*.* });
        }
        return snap;
    }

    pub fn restore(self: *const ImageSnapshot, img: *sd_image.Image) void {
        img.release();
        if (self.capacity_blocks > 0) _ = img.resize(self.capacity_blocks);
        for (self.blocks.items) |sb| {
            _ = img.write(sb.lba, &sb.data);
        }
    }
};

/// Write `telemetry`, `telemetry_dropped`, `faults`, and `has_critical_fault` JSON fields.
pub fn writeTelemetryAndFaultsJson(
    telemetry: *const cp.TelemetrySink,
    faults: *const cp.FaultSink,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try writer.writeAll(",\"telemetry\":[");
    for (telemetry.items(), 0..) |entry, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writer.writeAll("{\"subsystem\":");
        try writeJsonEscaped(writer, entry.subsystem);
        try writer.writeAll(",\"key\":");
        try writeJsonEscaped(writer, entry.key);
        try writer.writeAll(",\"value\":");
        switch (entry.value) {
            .int => |v| try writer.print("{d}", .{v}),
            .uint => |v| try writer.print("{d}", .{v}),
            .milli => |v| try writer.print("{d}", .{v}),
            .boolean => |v| try writer.print("{}", .{v}),
            .text => |v| try writeJsonEscaped(writer, v),
        }
        try writer.writeAll(",\"unit\":");
        try writeJsonEscaped(writer, entry.unit);
        try writer.writeByte('}');
    }
    try writer.print("],\"telemetry_dropped\":{d},\"faults\":[", .{telemetry.dropped});
    for (faults.items(), 0..) |f, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writer.writeAll("{\"code\":");
        try writeJsonEscaped(writer, f.code);
        try writer.writeAll(",\"subsystem\":");
        try writeJsonEscaped(writer, f.subsystem);
        try writer.writeAll(",\"severity\":");
        try writeJsonEscaped(writer, @tagName(f.severity));
        try writer.writeAll(",\"message\":");
        try writeJsonEscaped(writer, f.message);
        try writer.print(",\"timestamp_ns\":{d}}}", .{f.timestamp_ns});
    }
    try writer.print("],\"has_critical_fault\":{}}}", .{faults.hasCritical()});
}

pub const max_sd_file_bytes: usize = 32 * 1024 * 1024;
pub const max_sd_path_len: usize = 256;

pub const SdListItem = struct {
    path: []u8,
    size: u32,
    is_dir: bool,
};

pub const SdSummary = struct {
    file_count: usize = 0,
    total_bytes: u64 = 0,
};

/// Strictly validate a relative virtual SD card path against path traversal and
/// unsafe characters (rejects `..`, `.`, leading/trailing `/`, `\`, NUL, control
/// bytes, Windows/FAT reserved punctuation, dotfiles, and empty segments).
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

/// Write a JSON-escaped ASCII/UTF-8 string (including surrounding double quotes).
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

/// Merge `rel_path -> bytes` into `img` (preserving any existing FAT32 files on `img`)
/// and rebuild a clean contiguous FAT32 volume labeled `"EREADER"`.
pub fn upsertFileIntoImage(
    allocator: std.mem.Allocator,
    img: *sd_image.Image,
    rel_path: []const u8,
    bytes: []const u8,
) !void {
    try validateSdRelPath(rel_path);
    if (bytes.len > max_sd_file_bytes) return error.SdFileTooLarge;

    const root = try MemNode.createDir(allocator, "");
    defer root.deinitRecursive(allocator);

    if (try Fat32Bpb.parse(img)) |bpb| {
        try walkFat32Dir(allocator, img, bpb, bpb.root_clus, "", 0, null, root);
    }
    try root.upsertFile(allocator, rel_path, bytes);

    img.release();
    _ = try sd_mkimage.build(allocator, img, MemFolder{ .node = root }, "EREADER");
}

/// Count regular files and total payload bytes currently stored on `img`.
pub fn summarizeImage(allocator: std.mem.Allocator, img: *const sd_image.Image) SdSummary {
    var out: SdSummary = .{};
    const bpb = (Fat32Bpb.parse(img) catch return out) orelse return out;
    var items: std.ArrayList(SdListItem) = .empty;
    defer {
        for (items.items) |it| allocator.free(it.path);
        items.deinit(allocator);
    }
    walkFat32Dir(allocator, img, bpb, bpb.root_clus, "", 0, &items, null) catch return out;
    for (items.items) |it| {
        if (!it.is_dir) {
            out.file_count += 1;
            out.total_bytes += it.size;
        }
    }
    return out;
}

/// Write JSON listing of all files/directories currently present on `img`.
pub fn writeFilesJson(
    allocator: std.mem.Allocator,
    img: *const sd_image.Image,
    present: bool,
    mounted: bool,
    capacity_bytes: u64,
    writer: *std.Io.Writer,
) !void {
    try writer.print(
        "{{\"present\":{},\"mounted\":{},\"capacity_bytes\":{d},\"files\":[",
        .{ present, mounted, capacity_bytes },
    );

    if (present) {
        if (Fat32Bpb.parse(img) catch null) |bpb| {
            var items: std.ArrayList(SdListItem) = .empty;
            defer {
                for (items.items) |it| allocator.free(it.path);
                items.deinit(allocator);
            }
            walkFat32Dir(allocator, img, bpb, bpb.root_clus, "", 0, &items, null) catch {};
            for (items.items, 0..) |it, idx| {
                if (idx > 0) try writer.writeByte(',');
                try writer.writeAll("{\"path\":");
                try writeJsonEscaped(writer, it.path);
                try writer.print(",\"size\":{d},\"is_dir\":{}}}", .{ it.size, it.is_dir });
            }
        }
    }
    try writer.writeAll("]}");
}

const Fat32Bpb = struct {
    spc: u32,
    rsvd: u32,
    num_fats: u32,
    fat_sz: u32,
    root_clus: u32,
    data_start_lba: u32,
    capacity_blocks: u32,

    fn parse(img: *const sd_image.Image) error{InvalidFat32Image}!?Fat32Bpb {
        var b0: sd_image.Block = undefined;
        if (!img.read(0, &b0)) return null;
        if (b0[510] != 0x55 or b0[511] != 0xAA) return null;
        const bps = std.mem.readInt(u16, b0[11..13], .little);
        const spc: u32 = b0[13];
        const rsvd: u32 = std.mem.readInt(u16, b0[14..16], .little);
        const num_fats: u32 = b0[16];
        const fat_sz: u32 = std.mem.readInt(u32, b0[36..40], .little);
        const root_clus: u32 = std.mem.readInt(u32, b0[44..48], .little);
        if (bps != 512 or spc == 0 or rsvd == 0 or num_fats == 0 or fat_sz == 0 or root_clus < 2) {
            return error.InvalidFat32Image;
        }
        const fat_blocks = std.math.mul(u32, num_fats, fat_sz) catch return error.InvalidFat32Image;
        const data_start = std.math.add(u32, rsvd, fat_blocks) catch return error.InvalidFat32Image;
        if (data_start >= img.capacity_blocks) return error.InvalidFat32Image;
        const bpb: Fat32Bpb = .{
            .spc = spc,
            .rsvd = rsvd,
            .num_fats = num_fats,
            .fat_sz = fat_sz,
            .root_clus = root_clus,
            .data_start_lba = data_start,
            .capacity_blocks = img.capacity_blocks,
        };
        if (bpb.clusterLba(root_clus) == null) return error.InvalidFat32Image;
        return bpb;
    }

    fn nextCluster(self: Fat32Bpb, img: *const sd_image.Image, clus: u32) ?u32 {
        if (clus < 2) return null;
        const fat_sector = clus / 128;
        if (fat_sector >= self.fat_sz) return null;
        const fat_lba = std.math.add(u32, self.rsvd, fat_sector) catch return null;
        if (fat_lba >= self.capacity_blocks) return null;
        const fat_off: usize = @intCast((clus % 128) * 4);
        var blk: sd_image.Block = undefined;
        if (!img.read(fat_lba, &blk)) return null;
        const raw = std.mem.readInt(u32, blk[fat_off..][0..4], .little) & 0x0FFF_FFFF;
        if (raw < 2 or raw >= 0x0FFF_FFF8) return null;
        return raw;
    }

    fn clusterLba(self: Fat32Bpb, clus: u32) ?u32 {
        if (clus < 2) return null;
        const clus_blocks = std.math.mul(u32, clus - 2, self.spc) catch return null;
        const base_lba = std.math.add(u32, self.data_start_lba, clus_blocks) catch return null;
        if (base_lba >= self.capacity_blocks or self.spc > self.capacity_blocks - base_lba) return null;
        return base_lba;
    }
};

fn decodeShortName(raw: *const [11]u8, out: *[13]u8) []const u8 {
    var base_end: usize = 8;
    while (base_end > 0 and raw[base_end - 1] == ' ') : (base_end -= 1) {}
    var ext_end: usize = 3;
    while (ext_end > 0 and raw[8 + ext_end - 1] == ' ') : (ext_end -= 1) {}
    var n: usize = 0;
    for (raw[0..base_end]) |c| {
        out[n] = c;
        n += 1;
    }
    if (ext_end > 0) {
        out[n] = '.';
        n += 1;
        for (raw[8 .. 8 + ext_end]) |c| {
            out[n] = c;
            n += 1;
        }
    }
    return out[0..n];
}

fn readClusterFileBytes(
    allocator: std.mem.Allocator,
    img: *const sd_image.Image,
    bpb: Fat32Bpb,
    start_clus: u32,
    size: u32,
) ![]u8 {
    const out = try allocator.alloc(u8, size);
    errdefer allocator.free(out);
    if (size == 0) return out;

    var cur_opt: ?u32 = if (start_clus >= 2) start_clus else null;
    var copied: usize = 0;
    var guard: usize = 0;
    while (cur_opt) |clus| {
        if (copied >= size or guard >= 65_536) break;
        guard += 1;
        const base_lba = bpb.clusterLba(clus) orelse break;
        var s: u32 = 0;
        while (s < bpb.spc and copied < size) : (s += 1) {
            var blk: sd_image.Block = undefined;
            if (!img.read(base_lba + s, &blk)) {
                @memset(out[copied..], 0);
                return out;
            }
            const n = @min(@as(usize, 512), size - copied);
            @memcpy(out[copied .. copied + n], blk[0..n]);
            copied += n;
        }
        cur_opt = bpb.nextCluster(img, clus);
    }
    if (copied < size) @memset(out[copied..], 0);
    return out;
}

const MemNode = struct {
    name: []u8,
    is_dir: bool,
    data: []u8 = &.{},
    children: std.ArrayList(*MemNode) = .empty,

    fn createDir(allocator: std.mem.Allocator, name: []const u8) !*MemNode {
        const node = try allocator.create(MemNode);
        errdefer allocator.destroy(node);
        node.* = .{
            .name = try allocator.dupe(u8, name),
            .is_dir = true,
        };
        return node;
    }

    fn deinitRecursive(self: *MemNode, allocator: std.mem.Allocator) void {
        for (self.children.items) |child| child.deinitRecursive(allocator);
        self.children.deinit(allocator);
        if (self.data.len > 0) allocator.free(self.data);
        allocator.free(self.name);
        allocator.destroy(self);
    }

    fn upsertFile(self: *MemNode, allocator: std.mem.Allocator, rel_path: []const u8, bytes: []const u8) !void {
        var cur = self;
        var it = std.mem.splitScalar(u8, rel_path, '/');
        var prev_opt: ?[]const u8 = it.next();
        while (prev_opt) |seg| {
            const next_opt = it.next();
            if (next_opt != null) {
                var found: ?*MemNode = null;
                for (cur.children.items) |ch| {
                    if (ch.is_dir and std.ascii.eqlIgnoreCase(ch.name, seg)) {
                        found = ch;
                        break;
                    }
                }
                if (found) |dir_node| {
                    cur = dir_node;
                } else {
                    const dir_node = try MemNode.createDir(allocator, seg);
                    errdefer dir_node.deinitRecursive(allocator);
                    try cur.children.append(allocator, dir_node);
                    cur = dir_node;
                }
            } else {
                const copy = try allocator.dupe(u8, bytes);
                errdefer allocator.free(copy);
                for (cur.children.items) |ch| {
                    if (!ch.is_dir and std.ascii.eqlIgnoreCase(ch.name, seg)) {
                        if (ch.data.len > 0) allocator.free(ch.data);
                        ch.data = copy;
                        return;
                    }
                }
                const fname = try allocator.dupe(u8, seg);
                errdefer allocator.free(fname);
                const fnode = try allocator.create(MemNode);
                errdefer allocator.destroy(fnode);
                fnode.* = .{
                    .name = fname,
                    .is_dir = false,
                    .data = copy,
                };
                try cur.children.append(allocator, fnode);
            }
            prev_opt = next_opt;
        }
    }
};

const MemFolder = struct {
    node: *const MemNode,

    pub const Entry = struct {
        name: []const u8,
        kind: enum { file, directory, other },
    };

    pub fn list(self: MemFolder, allocator: std.mem.Allocator) ![]Entry {
        const out = try allocator.alloc(Entry, self.node.children.items.len);
        for (self.node.children.items, 0..) |ch, i| {
            out[i] = .{
                .name = ch.name,
                .kind = if (ch.is_dir) .directory else .file,
            };
        }
        return out;
    }

    pub fn free(allocator: std.mem.Allocator, entries: []Entry) void {
        allocator.free(entries);
    }

    pub fn sub(self: MemFolder, name: []const u8) !MemFolder {
        for (self.node.children.items) |ch| {
            if (ch.is_dir and std.mem.eql(u8, ch.name, name)) {
                return .{ .node = ch };
            }
        }
        return error.FileNotFound;
    }

    pub fn close(_: MemFolder) void {}

    pub fn size(self: MemFolder, name: []const u8) !u64 {
        for (self.node.children.items) |ch| {
            if (!ch.is_dir and std.mem.eql(u8, ch.name, name)) {
                return ch.data.len;
            }
        }
        return error.FileNotFound;
    }

    pub fn read(self: MemFolder, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        for (self.node.children.items) |ch| {
            if (!ch.is_dir and std.mem.eql(u8, ch.name, name)) {
                return allocator.dupe(u8, ch.data);
            }
        }
        return error.FileNotFound;
    }
};

fn walkFat32Dir(
    allocator: std.mem.Allocator,
    img: *const sd_image.Image,
    bpb: Fat32Bpb,
    dir_clus: u32,
    prefix: []const u8,
    depth: usize,
    list_out: ?*std.ArrayList(SdListItem),
    tree_out: ?*MemNode,
) anyerror!void {
    if (depth > 8) return;
    var lfn_slots: [20][13]u8 = undefined;
    var lfn_valid: [20]bool = @splat(false);
    var lfn_max: usize = 0;

    var cur_opt: ?u32 = dir_clus;
    var clus_guard: usize = 0;
    while (cur_opt) |clus| {
        if (clus_guard >= 4096) break;
        clus_guard += 1;
        const base_lba = bpb.clusterLba(clus) orelse return error.InvalidFat32Image;
        var s: u32 = 0;
        while (s < bpb.spc) : (s += 1) {
            var blk: sd_image.Block = undefined;
            if (!img.read(base_lba + s, &blk)) return;
            var off: usize = 0;
            while (off + 32 <= 512) : (off += 32) {
                const e = blk[off .. off + 32];
                if (e[0] == 0x00) return;
                if (e[0] == 0xE5) {
                    lfn_max = 0;
                    lfn_valid = @splat(false);
                    continue;
                }
                const attr = e[11];
                if (attr == 0x0F) {
                    const seq: usize = e[0] & 0x1F;
                    if (seq >= 1 and seq <= 20) {
                        const idx = seq - 1;
                        if ((e[0] & 0x40) != 0) {
                            lfn_valid = @splat(false);
                            lfn_max = seq;
                        }
                        const offsets = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
                        for (offsets, 0..) |uoff, ci| {
                            const u = std.mem.readInt(u16, e[uoff..][0..2], .little);
                            lfn_slots[idx][ci] = if (u == 0 or u == 0xFFFF) 0 else if (u < 0x80) @intCast(u) else '_';
                        }
                        lfn_valid[idx] = true;
                    }
                    continue;
                }
                if ((attr & 0x08) != 0) {
                    lfn_max = 0;
                    lfn_valid = @splat(false);
                    continue;
                }

                var lfn_buf: [260]u8 = undefined;
                var short_buf: [13]u8 = undefined;
                var name: []const u8 = decodeShortName(e[0..11], &short_buf);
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

                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or name.len == 0) continue;

                const hi: u32 = std.mem.readInt(u16, e[20..22], .little);
                const lo: u32 = std.mem.readInt(u16, e[26..28], .little);
                const first_clus: u32 = (hi << 16) | lo;
                const file_size: u32 = std.mem.readInt(u32, e[28..32], .little);
                const is_dir = (attr & 0x10) != 0;

                const full_path = if (prefix.len == 0)
                    try allocator.dupe(u8, name)
                else
                    try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
                defer allocator.free(full_path);

                if (list_out) |out_l| {
                    if (out_l.items.len < 2048) {
                        const dup_path = try allocator.dupe(u8, full_path);
                        errdefer allocator.free(dup_path);
                        try out_l.append(allocator, .{
                            .path = dup_path,
                            .size = if (is_dir) 0 else file_size,
                            .is_dir = is_dir,
                        });
                    }
                }
                if (is_dir) {
                    if (first_clus >= 2) {
                        try walkFat32Dir(allocator, img, bpb, first_clus, full_path, depth + 1, list_out, tree_out);
                    }
                } else if (tree_out) |root_tree| {
                    if (file_size <= max_sd_file_bytes) {
                        const fbytes = try readClusterFileBytes(allocator, img, bpb, first_clus, file_size);
                        defer allocator.free(fbytes);
                        validateSdRelPath(full_path) catch continue;
                        try root_tree.upsertFile(allocator, full_path, fbytes);
                    }
                }
            }
        }
        cur_opt = bpb.nextCluster(img, clus);
    }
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

    // 1. num_fats * fat_sz u32 overflow in BPB.
    {
        var img = sd_image.Image.init(gpa);
        defer img.deinit();
        _ = img.resize(2048);
        var b0: sd_image.Block = @splat(0);
        std.mem.writeInt(u16, b0[11..13], 512, .little);
        b0[13] = 8; // spc
        std.mem.writeInt(u16, b0[14..16], 32, .little); // rsvd
        b0[16] = 2; // num_fats
        std.mem.writeInt(u32, b0[36..40], 0x8000_0001, .little); // fat_sz -> 2 * fat_sz overflows u32
        std.mem.writeInt(u32, b0[44..48], 2, .little); // root_clus
        b0[510] = 0x55;
        b0[511] = 0xAA;
        try std.testing.expect(img.write(0, &b0));

        try std.testing.expectError(error.InvalidFat32Image, Fat32Bpb.parse(&img));
        try std.testing.expectError(error.InvalidFat32Image, upsertFileIntoImage(gpa, &img, "BOOKS/test.txt", "abc"));
        const sum = summarizeImage(gpa, &img);
        try std.testing.expectEqual(@as(usize, 0), sum.file_count);
    }

    // 2. rsvd + num_fats * fat_sz u32 overflow in BPB.
    {
        var img = sd_image.Image.init(gpa);
        defer img.deinit();
        _ = img.resize(2048);
        var b0: sd_image.Block = @splat(0);
        std.mem.writeInt(u16, b0[11..13], 512, .little);
        b0[13] = 8;
        std.mem.writeInt(u16, b0[14..16], 0xFFFF, .little); // rsvd
        b0[16] = 1; // num_fats
        std.mem.writeInt(u32, b0[36..40], 0xFFFF_FFF0, .little); // rsvd + fat_sz overflows u32
        std.mem.writeInt(u32, b0[44..48], 2, .little);
        b0[510] = 0x55;
        b0[511] = 0xAA;
        try std.testing.expect(img.write(0, &b0));

        try std.testing.expectError(error.InvalidFat32Image, Fat32Bpb.parse(&img));
    }

    // 3. Valid BPB, but clusterLba overflows u32 and nextCluster exceeds fat_sz.
    {
        var img = sd_image.Image.init(gpa);
        defer img.deinit();
        _ = img.resize(2048);
        var b0: sd_image.Block = @splat(0);
        std.mem.writeInt(u16, b0[11..13], 512, .little);
        b0[13] = 64; // spc
        std.mem.writeInt(u16, b0[14..16], 32, .little); // rsvd
        b0[16] = 2; // num_fats
        std.mem.writeInt(u32, b0[36..40], 8, .little); // fat_sz
        std.mem.writeInt(u32, b0[44..48], 2, .little); // root_clus
        b0[510] = 0x55;
        b0[511] = 0xAA;
        try std.testing.expect(img.write(0, &b0));

        const bpb = (try Fat32Bpb.parse(&img)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?u32, null), bpb.clusterLba(0x0FFF_FFF0));
        try std.testing.expectEqual(@as(?u32, null), bpb.clusterLba(1));
        try std.testing.expectEqual(@as(?u32, null), bpb.nextCluster(&img, bpb.fat_sz * 128));
        try std.testing.expectEqual(@as(?u32, null), bpb.nextCluster(&img, 0xFFFF_FFFF));
    }
}

test "web_sd MemNode.upsertFile has zero memory leaks on OOM at any allocation point" {
    const gpa = std.testing.allocator;
    var fail_index: usize = 0;
    while (fail_index < 12) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        const root = MemNode.createDir(alloc, "") catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer root.deinitRecursive(alloc);
        root.upsertFile(alloc, "BOOKS/sub/novel.epub", "hello-epub") catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        break;
    }
}
