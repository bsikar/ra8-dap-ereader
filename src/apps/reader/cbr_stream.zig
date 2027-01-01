//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding streaming RAR4 & RAR5 comic archive (`.cbr`) reader
//! (`RA8FW-2406`), compatible with `stream_zip.ReadAtHook` and the CBZ image
//! page pipeline.
//!
//! Streams stored-entry RAR4 (`method == 0x30`) and RAR5 (`method == 0`) comic
//! archives in O(1) RAM with path-traversal protection and IEEE CRC-32
//! verification, and returns explicit, user-actionable errors for compressed,
//! solid, or encrypted RAR archives.

const std = @import("std");
const builtin = @import("builtin");
const stream_zip = @import("stream_zip.zig");

pub const ReadAtHook = stream_zip.ReadAtHook;
pub const SliceSource = stream_zip.SliceSource;
pub const isSafePath = stream_zip.isSafeZipPath;
pub const ieeeCrc32 = stream_zip.ieeeCrc32;

pub const max_entry_name_len: usize = stream_zip.max_entry_name_len;
pub const max_cached_entries: usize = 64;
pub const max_uncompressed_entry_bytes: u32 = stream_zip.max_uncompressed_entry_bytes;
const io_chunk_bytes: usize = 1024;

pub const RAR4_SIG = [_]u8{ 0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00 };
pub const RAR5_SIG = [_]u8{ 0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00 };

pub const RarFormat = enum(u8) {
    unknown,
    rar4,
    rar5,
};

pub const CbrError = error{
    NotRarArchive,
    TruncatedArchive,
    CorruptHeader,
    EncryptedArchive,
    SolidArchiveUnsupported,
    CompressedRarUnsupported,
    UnsafePath,
    EntryNotFound,
    OutputBufferTooSmall,
    SizeMismatch,
    CrcMismatch,
    IoError,
    EmptyArchive,
};

/// Returns a clear user-facing diagnostic for CBR open/read failures (`RA8FW-2406`).
pub fn errorMessage(err: CbrError) []const u8 {
    return switch (err) {
        error.NotRarArchive => "Not a valid RAR4/RAR5 CBR archive",
        error.TruncatedArchive => "CBR archive is truncated",
        error.CorruptHeader => "CBR archive header is corrupt",
        error.EncryptedArchive => "Encrypted CBR/RAR archives are unsupported",
        error.SolidArchiveUnsupported => "Solid RAR unsupported - repack as stored CBR or CBZ",
        error.CompressedRarUnsupported => "Compressed RAR unsupported - convert to CBZ or stored CBR",
        error.UnsafePath => "Unsafe file path in CBR archive",
        error.EntryNotFound => "Page not found in CBR archive",
        error.OutputBufferTooSmall => "Page image exceeds decode buffer",
        error.SizeMismatch => "CBR entry size mismatch",
        error.CrcMismatch => "CBR entry CRC-32 verification failed",
        error.IoError => "Failed to read CBR archive from storage",
        error.EmptyArchive => "CBR archive contains no readable pages",
    };
}

/// Detects RAR4 vs RAR5 container signature from the first 7..8 bytes.
pub fn detectRarFormat(header: []const u8) RarFormat {
    if (header.len >= RAR5_SIG.len and std.mem.eql(u8, header[0..RAR5_SIG.len], &RAR5_SIG)) {
        return .rar5;
    }
    if (header.len >= RAR4_SIG.len and std.mem.eql(u8, header[0..RAR4_SIG.len], &RAR4_SIG)) {
        return .rar4;
    }
    return .unknown;
}

/// Metadata for a single file/directory entry inside a RAR4 or RAR5 CBR archive.
pub const CbrEntry = struct {
    name_buf: [max_entry_name_len]u8 = @splat(0),
    name_len: u16 = 0,
    data_offset: u64 = 0,
    packed_size: u64 = 0,
    unpacked_size: u64 = 0,
    crc32: u32 = 0,
    has_crc32: bool = false,
    method: u8 = 0,
    is_stored: bool = true,
    is_dir: bool = false,

    pub fn name(self: *const CbrEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn isDirectory(self: *const CbrEntry) bool {
        return self.is_dir or (self.name_len > 0 and self.name_buf[self.name_len - 1] == '/');
    }
};

pub const EntryCallback = *const fn (ctx: ?*anyopaque, entry: *const CbrEntry) bool;

/// Zero-heap streaming RAR4/RAR5 archive handle mirroring `StreamZipArchive`.
pub const StreamCbrArchive = struct {
    format: RarFormat = .unknown,
    entries: [max_cached_entries]CbrEntry = @splat(.{}),
    entry_count: usize = 0,
    total_file_count: u32 = 0,
    stored_file_count: u32 = 0,
    compressed_file_count: u32 = 0,
    is_solid: bool = false,
    truncated_entries: bool = false,

    /// Opens and scans a RAR4/RAR5 archive in-place (DTCM-stack-safe for Cortex-M85).
    /// Returns explicit `EncryptedArchive`, `SolidArchiveUnsupported`, or
    /// `CompressedRarUnsupported` when no stored pages can be served.
    pub noinline fn openInto(hook: ReadAtHook, out: *StreamCbrArchive) CbrError!void {
        @memset(std.mem.asBytes(out), 0);
        if (hook.file_size < RAR4_SIG.len) return error.NotRarArchive;

        var sig: [8]u8 = @splat(0);
        const got = hook.readAt(0, sig[0..@min(@as(usize, 8), @as(usize, @intCast(@min(hook.file_size, 8))))]);
        const fmt = detectRarFormat(sig[0..got]);
        if (fmt == .unknown) return error.NotRarArchive;
        out.format = fmt;

        const CacheCtx = struct {
            arch: *StreamCbrArchive,
            fn onEntry(ctx: ?*anyopaque, entry: *const CbrEntry) bool {
                const self: *@This() = @ptrCast(@alignCast(ctx.?));
                if (entry.isDirectory()) return true;
                self.arch.total_file_count +|= 1;
                if (entry.is_stored) {
                    self.arch.stored_file_count +|= 1;
                } else {
                    self.arch.compressed_file_count +|= 1;
                }
                if (self.arch.entry_count < max_cached_entries) {
                    self.arch.entries[self.arch.entry_count] = entry.*;
                    self.arch.entry_count += 1;
                } else {
                    self.arch.truncated_entries = true;
                }
                return true;
            }
        };
        var cctx = CacheCtx{ .arch = out };
        _ = try scanEntries(fmt, hook, &out.is_solid, @ptrCast(&cctx), CacheCtx.onEntry);

        if (out.total_file_count == 0) return error.EmptyArchive;
        if (out.stored_file_count == 0) {
            if (out.is_solid) return error.SolidArchiveUnsupported;
            if (out.compressed_file_count > 0) return error.CompressedRarUnsupported;
        }
    }

    /// Convenience wrapper returning `StreamCbrArchive` by value (host/tests only).
    pub fn open(hook: ReadAtHook) CbrError!StreamCbrArchive {
        if (builtin.os.tag == .freestanding) {
            @compileError("StreamCbrArchive.open returns ~10 KiB by value; use openInto on freestanding");
        }
        var arch: StreamCbrArchive = undefined;
        try openInto(hook, &arch);
        return arch;
    }

    pub fn hasCompressedOnlyEntries(self: *const StreamCbrArchive) bool {
        return self.compressed_file_count > 0 and self.stored_file_count == 0;
    }

    pub fn findCachedEntry(self: *const StreamCbrArchive, target_name: []const u8) ?*const CbrEntry {
        for (0..self.entry_count) |i| {
            if (std.mem.eql(u8, self.entries[i].name(), target_name)) {
                return &self.entries[i];
            }
        }
        return null;
    }

    pub noinline fn findEntryByName(
        self: *const StreamCbrArchive,
        hook: ReadAtHook,
        target_name: []const u8,
    ) CbrError!?CbrEntry {
        if (!isSafePath(target_name)) return error.UnsafePath;
        if (self.findCachedEntry(target_name)) |cached| return cached.*;
        if (!self.truncated_entries) return null;

        const FindCtx = struct {
            needle: []const u8,
            found: ?CbrEntry = null,
            fn onEntry(ctx: ?*anyopaque, entry: *const CbrEntry) bool {
                const fc: *@This() = @ptrCast(@alignCast(ctx.?));
                if (std.mem.eql(u8, entry.name(), fc.needle)) {
                    fc.found = entry.*;
                    return false;
                }
                return true;
            }
        };
        var fctx = FindCtx{ .needle = target_name };
        var dummy_solid = self.is_solid;
        _ = try scanEntries(self.format, hook, &dummy_solid, @ptrCast(&fctx), FindCtx.onEntry);
        return fctx.found;
    }

    pub noinline fn iterateEntries(
        self: *const StreamCbrArchive,
        hook: ReadAtHook,
        ctx: ?*anyopaque,
        callback: EntryCallback,
    ) CbrError!usize {
        if (self.format == .unknown) return error.NotRarArchive;
        var dummy_solid = self.is_solid;
        return scanEntries(self.format, hook, &dummy_solid, ctx, callback);
    }

    pub fn readEntryData(
        self: *const StreamCbrArchive,
        hook: ReadAtHook,
        entry: *const CbrEntry,
        out_buf: []u8,
    ) CbrError![]const u8 {
        _ = self;
        return readEntryDataImpl(hook, entry, out_buf);
    }

    pub fn readEntryByName(
        self: *const StreamCbrArchive,
        hook: ReadAtHook,
        entry_name: []const u8,
        out_buf: []u8,
    ) CbrError![]const u8 {
        const entry = (try self.findEntryByName(hook, entry_name)) orelse return error.EntryNotFound;
        return readEntryDataImpl(hook, &entry, out_buf);
    }
};

/// Reads and CRC-verifies a stored RAR4/RAR5 entry directly into `out_buf`.
pub noinline fn readEntryData(hook: ReadAtHook, entry: *const CbrEntry, out_buf: []u8) CbrError![]const u8 {
    return readEntryDataImpl(hook, entry, out_buf);
}

fn readEntryDataImpl(hook: ReadAtHook, entry: *const CbrEntry, out_buf: []u8) CbrError![]const u8 {
    if (!isSafePath(entry.name())) return error.UnsafePath;
    if (!entry.is_stored) return error.CompressedRarUnsupported;
    if (entry.packed_size != entry.unpacked_size) return error.SizeMismatch;
    if (entry.unpacked_size > max_uncompressed_entry_bytes) return error.OutputBufferTooSmall;
    if (entry.unpacked_size > out_buf.len) return error.OutputBufferTooSmall;

    const end_off = std.math.add(u64, entry.data_offset, entry.packed_size) catch return error.TruncatedArchive;
    if (end_off > hook.file_size) return error.TruncatedArchive;

    const total_len: usize = @intCast(entry.unpacked_size);
    var done: usize = 0;
    while (done < total_len) {
        const step = @min(io_chunk_bytes, total_len - done);
        const got = hook.readAt(entry.data_offset + done, out_buf[done .. done + step]);
        if (got != step) return error.IoError;
        done += got;
    }

    if (entry.has_crc32) {
        const actual_crc = ieeeCrc32(out_buf[0..total_len]);
        if (actual_crc != entry.crc32) return error.CrcMismatch;
    }
    return out_buf[0..total_len];
}

fn readExact(hook: ReadAtHook, offset: u64, dst: []u8) CbrError!void {
    if (dst.len == 0) return;
    const end = std.math.add(u64, offset, dst.len) catch return error.TruncatedArchive;
    if (end > hook.file_size) return error.TruncatedArchive;
    const got = hook.readAt(offset, dst);
    if (got != dst.len) return error.IoError;
}

fn normalizeEntryName(raw: []const u8, dst: *[max_entry_name_len]u8) ?u16 {
    if (raw.len == 0 or raw.len > max_entry_name_len) return null;
    for (raw, 0..) |b, i| {
        dst[i] = if (b == '\\') '/' else b;
    }
    const cleaned = dst[0..raw.len];
    if (!isSafePath(cleaned)) return null;
    return @intCast(raw.len);
}

fn scanEntries(
    fmt: RarFormat,
    hook: ReadAtHook,
    is_solid_out: *bool,
    ctx: ?*anyopaque,
    callback: EntryCallback,
) CbrError!usize {
    return switch (fmt) {
        .rar4 => scanRar4(hook, is_solid_out, ctx, callback),
        .rar5 => scanRar5(hook, is_solid_out, ctx, callback),
        .unknown => error.NotRarArchive,
    };
}

fn scanRar4(
    hook: ReadAtHook,
    is_solid_out: *bool,
    ctx: ?*anyopaque,
    callback: EntryCallback,
) CbrError!usize {
    var pos: u64 = RAR4_SIG.len;
    var delivered: usize = 0;

    while (pos + 7 <= hook.file_size) {
        var base: [7]u8 = undefined;
        try readExact(hook, pos, &base);
        const head_type = base[2];
        const head_flags = std.mem.readInt(u16, base[3..5], .little);
        const head_size: u64 = std.mem.readInt(u16, base[5..7], .little);
        if (head_size < 7) return error.CorruptHeader;
        const hdr_end = std.math.add(u64, pos, head_size) catch return error.CorruptHeader;
        if (hdr_end > hook.file_size) return error.TruncatedArchive;

        if (head_type == 0x73) {
            // MAIN_HEAD
            if ((head_flags & 0x0080) != 0) return error.EncryptedArchive; // MHD_PASSWORD
            if ((head_flags & 0x0008) != 0) is_solid_out.* = true; // MHD_SOLID
            pos = hdr_end;
            continue;
        }
        if (head_type == 0x7B) {
            // ENDARC_HEAD
            break;
        }
        if (head_type == 0x74) {
            // FILE_HEAD
            if (head_size < 32) return error.CorruptHeader;
            if ((head_flags & 0x0004) != 0) return error.EncryptedArchive; // LHD_PASSWORD
            if ((head_flags & 0x0010) != 0) is_solid_out.* = true; // LHD_SOLID

            var fh: [33]u8 = @splat(0);
            const need_fh: usize = if ((head_flags & 0x0100) != 0) 33 else 25;
            if (7 + need_fh > head_size) return error.CorruptHeader;
            try readExact(hook, pos + 7, fh[0..need_fh]);

            var pack_size: u64 = std.mem.readInt(u32, fh[0..4], .little);
            var unp_size: u64 = std.mem.readInt(u32, fh[4..8], .little);
            const file_crc = std.mem.readInt(u32, fh[9..13], .little);
            const method = fh[18];
            const name_size: usize = std.mem.readInt(u16, fh[19..21], .little);
            if ((head_flags & 0x0100) != 0) {
                pack_size |= @as(u64, std.mem.readInt(u32, fh[25..29], .little)) << 32;
                unp_size |= @as(u64, std.mem.readInt(u32, fh[29..33], .little)) << 32;
            }

            const name_off: u64 = pos + 7 + need_fh;
            if (name_off + name_size > hdr_end) return error.CorruptHeader;
            const next_block = std.math.add(u64, hdr_end, pack_size) catch return error.TruncatedArchive;
            if (next_block > hook.file_size) return error.TruncatedArchive;

            if (name_size > 0 and name_size <= max_entry_name_len) {
                var raw_name: [max_entry_name_len]u8 = undefined;
                try readExact(hook, name_off, raw_name[0..name_size]);
                var entry = CbrEntry{
                    .data_offset = hdr_end,
                    .packed_size = pack_size,
                    .unpacked_size = unp_size,
                    .crc32 = file_crc,
                    .has_crc32 = true,
                    .method = method,
                    .is_stored = (method == 0x30),
                    .is_dir = ((head_flags & 0x00E0) == 0x00E0),
                };
                if (normalizeEntryName(raw_name[0..name_size], &entry.name_buf)) |nlen| {
                    entry.name_len = nlen;
                    delivered += 1;
                    if (!callback(ctx, &entry)) return delivered;
                } else {
                    return error.UnsafePath;
                }
            }
            pos = next_block;
            continue;
        }

        // Other RAR4 block: optional 4-byte ADD_SIZE when bit 0x8000 is set.
        var add_size: u64 = 0;
        if ((head_flags & 0x8000) != 0 and head_size >= 11) {
            var add_raw: [4]u8 = undefined;
            try readExact(hook, pos + 7, &add_raw);
            add_size = std.mem.readInt(u32, &add_raw, .little);
        }
        pos = std.math.add(u64, hdr_end, add_size) catch return error.TruncatedArchive;
    }
    return delivered;
}

const VintResult = struct { value: u64, next: usize };

fn readVint(buf: []const u8, start: usize) CbrError!VintResult {
    var val: u64 = 0;
    var shift: u6 = 0;
    var i: usize = start;
    while (i < buf.len and i - start < 10) : (i += 1) {
        const b = buf[i];
        val |= @as(u64, b & 0x7F) << shift;
        if ((b & 0x80) == 0) return .{ .value = val, .next = i + 1 };
        if (shift >= 57) return error.CorruptHeader;
        shift += 7;
    }
    return error.CorruptHeader;
}

fn scanRar5(
    hook: ReadAtHook,
    is_solid_out: *bool,
    ctx: ?*anyopaque,
    callback: EntryCallback,
) CbrError!usize {
    var pos: u64 = RAR5_SIG.len;
    var delivered: usize = 0;
    var hdr_buf: [512]u8 = undefined;

    while (pos + 6 <= hook.file_size) {
        // Read initial 16 bytes to decode CRC32 (4 B) + header_size vint (1..10 B).
        const peek_len: usize = @intCast(@min(@as(u64, 16), hook.file_size - pos));
        try readExact(hook, pos, hdr_buf[0..peek_len]);
        const expected_crc = std.mem.readInt(u32, hdr_buf[0..4], .little);
        const hsz = try readVint(hdr_buf[0..peek_len], 4);
        const body_start: u64 = pos + hsz.next;
        const body_len: u64 = hsz.value;
        if (body_len == 0 or body_len > 65536) return error.CorruptHeader;
        const hdr_end = std.math.add(u64, body_start, body_len) catch return error.CorruptHeader;
        if (hdr_end > hook.file_size) return error.TruncatedArchive;

        const full_len_u64 = (hsz.next - 4) + body_len;
        if (full_len_u64 > hdr_buf.len) {
            // Large non-file header: read just header prefix to find type/flags/data_size and skip.
            try readExact(hook, body_start, hdr_buf[0..@min(@as(usize, 64), @as(usize, @intCast(body_len)))]);
            const htype = try readVint(&hdr_buf, 0);
            if (htype.value == 4) return error.EncryptedArchive;
            if (htype.value == 5) break;
            const hflags = try readVint(&hdr_buf, htype.next);
            var cur = hflags.next;
            if ((hflags.value & 0x0001) != 0) cur = (try readVint(&hdr_buf, cur)).next;
            var data_size: u64 = 0;
            if ((hflags.value & 0x0002) != 0) data_size = (try readVint(&hdr_buf, cur)).value;
            pos = std.math.add(u64, hdr_end, data_size) catch return error.TruncatedArchive;
            continue;
        }

        const full_len: usize = @intCast(full_len_u64);
        try readExact(hook, pos + 4, hdr_buf[0..full_len]);
        if (ieeeCrc32(hdr_buf[0..full_len]) != expected_crc) return error.CorruptHeader;

        const body = hdr_buf[hsz.next - 4 .. full_len];
        const htype = try readVint(body, 0);
        const hflags = try readVint(body, htype.next);
        var cur = hflags.next;

        var extra_size: u64 = 0;
        if ((hflags.value & 0x0001) != 0) {
            const ex = try readVint(body, cur);
            extra_size = ex.value;
            cur = ex.next;
        }
        var data_size: u64 = 0;
        if ((hflags.value & 0x0002) != 0) {
            const ds = try readVint(body, cur);
            data_size = ds.value;
            cur = ds.next;
        }

        const next_block = std.math.add(u64, hdr_end, data_size) catch return error.TruncatedArchive;
        if (next_block > hook.file_size) return error.TruncatedArchive;

        if (htype.value == 4) return error.EncryptedArchive; // Archive encryption header
        if (htype.value == 5) break; // End of archive
        if (htype.value == 1) {
            // Main archive header
            if (cur < body.len) {
                const aflags = try readVint(body, cur);
                if ((aflags.value & 0x0004) != 0) is_solid_out.* = true;
            }
            pos = next_block;
            continue;
        }

        if (htype.value == 2) {
            // File header
            const fflags = try readVint(body, cur);
            cur = fflags.next;
            const unp_v = try readVint(body, cur);
            cur = unp_v.next;
            const attr_v = try readVint(body, cur);
            cur = attr_v.next;
            if ((fflags.value & 0x0002) != 0) {
                if (cur + 4 > body.len) return error.CorruptHeader;
                cur += 4; // mtime
            }
            var crc32_val: u32 = 0;
            const has_crc = (fflags.value & 0x0004) != 0;
            if (has_crc) {
                if (cur + 4 > body.len) return error.CorruptHeader;
                crc32_val = std.mem.readInt(u32, body[cur..][0..4], .little);
                cur += 4;
            }
            const comp_v = try readVint(body, cur);
            cur = comp_v.next;
            if ((comp_v.value & 0x40) != 0) is_solid_out.* = true; // solid bit
            const method: u8 = @intCast((comp_v.value >> 7) & 0x07);

            const os_v = try readVint(body, cur);
            cur = os_v.next;
            const nlen_v = try readVint(body, cur);
            cur = nlen_v.next;
            const name_len: usize = @intCast(nlen_v.value);
            if (cur + name_len > body.len) return error.CorruptHeader;
            const raw_name = body[cur .. cur + name_len];
            cur += name_len;

            // Check extra area for file encryption record (type == 0x01).
            if (extra_size > 0 and cur + extra_size <= body.len) {
                var epos = cur;
                const eend = cur + @as(usize, @intCast(extra_size));
                while (epos < eend) {
                    const rec_sz = try readVint(body, epos);
                    epos = rec_sz.next;
                    if (epos + rec_sz.value > eend) break;
                    const rec_type = try readVint(body, epos);
                    if (rec_type.value == 0x01) return error.EncryptedArchive;
                    epos += @intCast(rec_sz.value);
                }
            }

            if (name_len > 0 and name_len <= max_entry_name_len) {
                var entry = CbrEntry{
                    .data_offset = hdr_end,
                    .packed_size = data_size,
                    .unpacked_size = unp_v.value,
                    .crc32 = crc32_val,
                    .has_crc32 = has_crc,
                    .method = method,
                    .is_stored = (method == 0),
                    .is_dir = ((fflags.value & 0x0001) != 0),
                };
                if (normalizeEntryName(raw_name, &entry.name_buf)) |clen| {
                    entry.name_len = clen;
                    delivered += 1;
                    if (!callback(ctx, &entry)) return delivered;
                } else {
                    return error.UnsafePath;
                }
            }
        }
        pos = next_block;
    }
    return delivered;
}

// --- Unit tests with synthetic RAR4 & RAR5 archives ---

fn appendVint(out: *std.ArrayList(u8), allocator: std.mem.Allocator, val_in: u64) !void {
    var v = val_in;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try out.append(allocator, b);
        if (v == 0) break;
    }
}

fn buildTestRar4(
    allocator: std.mem.Allocator,
    files: []const struct { name: []const u8, data: []const u8, method: u8, flags: u16 },
    main_flags: u16,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &RAR4_SIG);

    // MAIN_HEAD (13 bytes)
    var mh: [13]u8 = @splat(0);
    mh[2] = 0x73;
    std.mem.writeInt(u16, mh[3..5], main_flags, .little);
    std.mem.writeInt(u16, mh[5..7], 13, .little);
    try out.appendSlice(allocator, &mh);

    for (files) |f| {
        const hsz: u16 = @intCast(32 + f.name.len);
        var fh: [32]u8 = @splat(0);
        fh[2] = 0x74;
        std.mem.writeInt(u16, fh[3..5], f.flags, .little);
        std.mem.writeInt(u16, fh[5..7], hsz, .little);
        std.mem.writeInt(u32, fh[7..11], @intCast(f.data.len), .little);
        std.mem.writeInt(u32, fh[11..15], @intCast(f.data.len), .little);
        std.mem.writeInt(u32, fh[16..20], ieeeCrc32(f.data), .little);
        fh[24] = 29;
        fh[25] = f.method;
        std.mem.writeInt(u16, fh[26..28], @intCast(f.name.len), .little);
        try out.appendSlice(allocator, &fh);
        try out.appendSlice(allocator, f.name);
        try out.appendSlice(allocator, f.data);
    }

    // ENDARC_HEAD (7 bytes)
    var eh: [7]u8 = @splat(0);
    eh[2] = 0x7B;
    std.mem.writeInt(u16, eh[5..7], 7, .little);
    try out.appendSlice(allocator, &eh);
    return out.toOwnedSlice(allocator);
}

fn appendRar5Block(out: *std.ArrayList(u8), allocator: std.mem.Allocator, body: []const u8, data: []const u8) !void {
    var sz_buf: std.ArrayList(u8) = .empty;
    defer sz_buf.deinit(allocator);
    try appendVint(&sz_buf, allocator, body.len);

    var crc_input: std.ArrayList(u8) = .empty;
    defer crc_input.deinit(allocator);
    try crc_input.appendSlice(allocator, sz_buf.items);
    try crc_input.appendSlice(allocator, body);
    const crc = ieeeCrc32(crc_input.items);

    var crc_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, crc, .little);
    try out.appendSlice(allocator, &crc_bytes);
    try out.appendSlice(allocator, crc_input.items);
    try out.appendSlice(allocator, data);
}

fn buildTestRar5(
    allocator: std.mem.Allocator,
    files: []const struct { name: []const u8, data: []const u8, method: u8, solid: bool },
    encrypted_archive: bool,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &RAR5_SIG);

    if (encrypted_archive) {
        var enc_body: std.ArrayList(u8) = .empty;
        defer enc_body.deinit(allocator);
        try appendVint(&enc_body, allocator, 4); // type = Archive encryption
        try appendVint(&enc_body, allocator, 0); // flags
        try appendRar5Block(&out, allocator, enc_body.items, &.{});
        return out.toOwnedSlice(allocator);
    }

    // Main header
    var mh: std.ArrayList(u8) = .empty;
    defer mh.deinit(allocator);
    try appendVint(&mh, allocator, 1); // MAIN
    try appendVint(&mh, allocator, 0); // flags
    try appendVint(&mh, allocator, 0); // archive flags
    try appendRar5Block(&out, allocator, mh.items, &.{});

    for (files) |f| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        try appendVint(&body, allocator, 2); // FILE
        try appendVint(&body, allocator, 0x0002); // data area present
        try appendVint(&body, allocator, f.data.len); // data_size
        try appendVint(&body, allocator, 0x0004); // file_flags: CRC32 present
        try appendVint(&body, allocator, f.data.len); // unpacked_size
        try appendVint(&body, allocator, 0); // attributes
        var crc_b: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc_b, ieeeCrc32(f.data), .little);
        try body.appendSlice(allocator, &crc_b);
        const comp_info: u64 = (@as(u64, f.method) << 7) | (if (f.solid) @as(u64, 0x40) else 0);
        try appendVint(&body, allocator, comp_info);
        try appendVint(&body, allocator, 0); // host_os
        try appendVint(&body, allocator, f.name.len);
        try body.appendSlice(allocator, f.name);
        try appendRar5Block(&out, allocator, body.items, f.data);
    }

    // End header
    var eh: std.ArrayList(u8) = .empty;
    defer eh.deinit(allocator);
    try appendVint(&eh, allocator, 5); // END
    try appendVint(&eh, allocator, 0);
    try appendRar5Block(&out, allocator, eh.items, &.{});
    return out.toOwnedSlice(allocator);
}

test "RA8FW-2406: StreamCbrArchive streams stored RAR4 & RAR5 comic pages with CRC verification" {
    const page1 = "\xFF\xD8\xFF\xE0FAKE_JPEG_PAGE_01\xFF\xD9";
    const page2 = "\x89PNG\r\n\x1A\nFAKE_PNG_PAGE_02";

    // 1. RAR4 stored comic archive (including Windows backslash path normalization).
    const rar4 = try buildTestRar4(std.testing.allocator, &.{
        .{ .name = "vol01\\page01.jpg", .data = page1, .method = 0x30, .flags = 0 },
        .{ .name = "vol01\\page02.png", .data = page2, .method = 0x30, .flags = 0 },
    }, 0);
    defer std.testing.allocator.free(rar4);

    var src4 = SliceSource.init(rar4);
    const arch4 = try StreamCbrArchive.open(src4.hook());
    try std.testing.expectEqual(RarFormat.rar4, arch4.format);
    try std.testing.expectEqual(@as(u32, 2), arch4.stored_file_count);

    var out_buf: [128]u8 = undefined;
    const d1 = try arch4.readEntryByName(src4.hook(), "vol01/page01.jpg", &out_buf);
    try std.testing.expectEqualStrings(page1, d1);
    const d2 = try arch4.readEntryByName(src4.hook(), "vol01/page02.png", &out_buf);
    try std.testing.expectEqualStrings(page2, d2);

    // 2. RAR5 stored comic archive.
    const rar5 = try buildTestRar5(std.testing.allocator, &.{
        .{ .name = "001.jpg", .data = page1, .method = 0, .solid = false },
        .{ .name = "002.png", .data = page2, .method = 0, .solid = false },
    }, false);
    defer std.testing.allocator.free(rar5);

    var src5 = SliceSource.init(rar5);
    const arch5 = try StreamCbrArchive.open(src5.hook());
    try std.testing.expectEqual(RarFormat.rar5, arch5.format);
    try std.testing.expectEqual(@as(u32, 2), arch5.stored_file_count);
    const r5p1 = try arch5.readEntryByName(src5.hook(), "001.jpg", &out_buf);
    try std.testing.expectEqualStrings(page1, r5p1);

    // CRC corruption detected cleanly.
    const bad5 = try std.testing.allocator.dupe(u8, rar5);
    defer std.testing.allocator.free(bad5);
    bad5[arch5.entries[0].data_offset] ^= 0xFF;
    var bad_src = SliceSource.init(bad5);
    try std.testing.expectError(error.CrcMismatch, arch5.readEntryData(bad_src.hook(), &arch5.entries[0], &out_buf));
}

test "RA8FW-2406: StreamCbrArchive reports clean informative errors for compressed, solid, encrypted, and unsafe RARs" {
    // Compressed RAR4 (method 0x33)
    const comp4 = try buildTestRar4(std.testing.allocator, &.{
        .{ .name = "001.jpg", .data = "compressed-bytes", .method = 0x33, .flags = 0 },
    }, 0);
    defer std.testing.allocator.free(comp4);
    var s_comp4 = SliceSource.init(comp4);
    try std.testing.expectError(error.CompressedRarUnsupported, StreamCbrArchive.open(s_comp4.hook()));
    try std.testing.expect(std.mem.indexOf(u8, errorMessage(error.CompressedRarUnsupported), "CBZ") != null);

    // Solid compressed RAR5
    const solid5 = try buildTestRar5(std.testing.allocator, &.{
        .{ .name = "001.jpg", .data = "solid-bytes", .method = 3, .solid = true },
    }, false);
    defer std.testing.allocator.free(solid5);
    var s_solid5 = SliceSource.init(solid5);
    try std.testing.expectError(error.SolidArchiveUnsupported, StreamCbrArchive.open(s_solid5.hook()));

    // Encrypted RAR4 (MHD_PASSWORD) & Encrypted RAR5
    const enc4 = try buildTestRar4(std.testing.allocator, &.{}, 0x0080);
    defer std.testing.allocator.free(enc4);
    var s_enc4 = SliceSource.init(enc4);
    try std.testing.expectError(error.EncryptedArchive, StreamCbrArchive.open(s_enc4.hook()));

    const enc5 = try buildTestRar5(std.testing.allocator, &.{}, true);
    defer std.testing.allocator.free(enc5);
    var s_enc5 = SliceSource.init(enc5);
    try std.testing.expectError(error.EncryptedArchive, StreamCbrArchive.open(s_enc5.hook()));

    // Path traversal rejected
    const trav = try buildTestRar4(std.testing.allocator, &.{
        .{ .name = "../etc/passwd", .data = "nope", .method = 0x30, .flags = 0 },
    }, 0);
    defer std.testing.allocator.free(trav);
    var s_trav = SliceSource.init(trav);
    try std.testing.expectError(error.UnsafePath, StreamCbrArchive.open(s_trav.hook()));
}
