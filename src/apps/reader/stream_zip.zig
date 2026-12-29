//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding streaming random-access ZIP archive reader.
//! Locates EOCD via a bounded 4 KiB backward sliding window over the file tail
//! (<= 65,557 B), streams Central Directory headers in 4 KiB chunks (O(1) RAM),
//! and reads/inflates individual entries by direct Local File Header seek with
//! path-traversal, zip-bomb, ZIP64 sentinel, size, and IEEE CRC-32 validation.
//! Freestanding Cortex-M85 compatible (<= 5 KiB stack).

const std = @import("std");
const builtin = @import("builtin");
const zip_mod = @import("zip_reader.zig");

pub const max_entry_name_len: usize = zip_mod.max_entry_name_len;
pub const max_cached_entries: usize = 64;
pub const stream_window_bytes: usize = 4096;
pub const scan_window_bytes: usize = 1024;
pub const max_eocd_tail_bytes: u64 = 22 + 65535;
pub const max_uncompressed_entry_bytes: u32 = zip_mod.max_uncompressed_entry_bytes;
pub const max_compression_ratio: u64 = zip_mod.max_compression_ratio;
pub const zip_bomb_ratio_threshold_bytes: u32 = zip_mod.zip_bomb_ratio_threshold_bytes;

pub const isSafeZipPath = zip_mod.isSafeZipPath;
pub const CompressionMethod = zip_mod.CompressionMethod;
pub const ZipError = zip_mod.ZipError;
pub const inflateRaw = zip_mod.inflateRaw;
pub const ieeeCrc32 = zip_mod.ieeeCrc32;

const EOCD_SIG: u32 = 0x0605_4b50;
const CDH_SIG: u32 = 0x0201_4b50;
const LFH_SIG: u32 = 0x0403_4b50;
const ZIP64_SENTINEL_16: u16 = 0xFFFF;
const ZIP64_SENTINEL_32: u32 = 0xFFFF_FFFF;

pub const StreamZipError = ZipError || error{
    Zip64Unsupported,
    ScratchBufferTooSmall,
    IoError,
};

pub const ReadAtFn = *const fn (ctx: ?*anyopaque, offset: u64, dst: []u8) usize;

/// Random-access byte source hook for SD/FAT32/flash/virtual archives.
pub const ReadAtHook = struct {
    ctx: ?*anyopaque = null,
    file_size: u64 = 0,
    read_at: ReadAtFn,

    pub fn readAt(self: ReadAtHook, offset: u64, dst: []u8) usize {
        if (dst.len == 0 or offset >= self.file_size) return 0;
        const avail_u64 = self.file_size - offset;
        const capped_len: usize = @intCast(@min(@as(u64, dst.len), avail_u64));
        const got = self.read_at(self.ctx, offset, dst[0..capped_len]);
        return @min(got, capped_len);
    }
};

/// In-memory byte-slice `ReadAtHook` adapter with read telemetry for tests.
pub const SliceSource = struct {
    data: []const u8,
    bytes_read: u64 = 0,
    read_calls: u64 = 0,

    pub fn init(data: []const u8) SliceSource {
        return .{ .data = data };
    }

    pub fn hook(self: *SliceSource) ReadAtHook {
        return .{
            .ctx = @ptrCast(self),
            .file_size = @as(u64, self.data.len),
            .read_at = readAtImpl,
        };
    }

    fn readAtImpl(ctx: ?*anyopaque, offset: u64, dst: []u8) usize {
        const self: *SliceSource = @ptrCast(@alignCast(ctx orelse return 0));
        if (offset >= self.data.len or dst.len == 0) return 0;
        const start: usize = @intCast(offset);
        const avail = self.data.len - start;
        const n = @min(avail, dst.len);
        @memcpy(dst[0..n], self.data[start .. start + n]);
        self.bytes_read += n;
        self.read_calls += 1;
        return n;
    }
};

/// Metadata for a single ZIP Central Directory entry.
pub const StreamZipEntry = struct {
    name_buf: [max_entry_name_len]u8 = @splat(0),
    name_len: u16 = 0,
    method: CompressionMethod = .stored,
    crc32: u32 = 0,
    compressed_size: u32 = 0,
    uncompressed_size: u32 = 0,
    local_header_offset: u64 = 0,

    pub fn name(self: *const StreamZipEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn isDirectory(self: *const StreamZipEntry) bool {
        return self.name_len > 0 and self.name_buf[self.name_len - 1] == '/';
    }
};

/// Callback for `StreamZipArchive.iterateEntries`. Return `true` to continue
/// iterating or `false` to stop early.
pub const EntryCallback = *const fn (ctx: ?*anyopaque, entry: *const StreamZipEntry) bool;

/// Streaming ZIP archive handle with a bounded in-place cache of the first
/// `MAX_CACHED_ENTRIES` file entries and O(1)-RAM Central Directory streaming.
pub const StreamZipArchive = struct {
    entries: [max_cached_entries]StreamZipEntry = @splat(.{}),
    entry_count: usize = 0,
    central_dir_offset: u64 = 0,
    central_dir_size: u64 = 0,
    eocd_offset: u64 = 0,
    total_entries: u32 = 0,
    total_file_count: u32 = 0,
    truncated_entries: bool = false,

    /// Opens an archive into a caller-provided `StreamZipArchive` in-place
    /// (e.g. in `.bss` or SDRAM) so callers avoid DTCM stack bloat.
    pub noinline fn openInto(hook: ReadAtHook, out: *StreamZipArchive) StreamZipError!void {
        @memset(std.mem.asBytes(out), 0);

        const eocd = try locateEocd(hook);
        out.central_dir_offset = eocd.central_dir_offset;
        out.central_dir_size = eocd.central_dir_size;
        out.eocd_offset = eocd.eocd_offset;
        out.total_entries = eocd.total_entries;

        try populateCacheFromCd(hook, out);
    }

    /// Convenience wrapper that returns a `StreamZipArchive` by value (host/tests only).
    /// Embedded callers with tight DTCM stacks must use `openInto`.
    pub fn open(hook: ReadAtHook) StreamZipError!StreamZipArchive {
        if (builtin.os.tag == .freestanding) {
            @compileError("StreamZipArchive.open returns ~10 KiB by value; use StreamZipArchive.openInto on freestanding");
        }
        var archive: StreamZipArchive = undefined;
        try openInto(hook, &archive);
        return archive;
    }

    /// Fast zero-I/O lookup in the bounded in-memory entry cache.
    pub fn findCachedEntry(self: *const StreamZipArchive, target_name: []const u8) ?*const StreamZipEntry {
        for (0..self.entry_count) |i| {
            if (std.mem.eql(u8, self.entries[i].name(), target_name)) {
                return &self.entries[i];
            }
        }
        return null;
    }

    /// Finds an entry by exact path. Checks the bounded in-memory cache first,
    /// then streams the entire Central Directory in 4 KiB chunks (O(1) RAM)
    /// when needed (e.g. 4,000+ entry archives or directory entries).
    pub noinline fn findEntryByName(
        self: *const StreamZipArchive,
        hook: ReadAtHook,
        target_name: []const u8,
    ) StreamZipError!?StreamZipEntry {
        if (!isSafeZipPath(target_name)) return error.UnsafePath;

        if (self.findCachedEntry(target_name)) |cached| {
            return cached.*;
        }

        const want_dir = target_name.len > 0 and target_name[target_name.len - 1] == '/';
        if (!self.truncated_entries and !want_dir) {
            return null;
        }
        if (self.total_entries == 0) {
            return null;
        }

        return findEntryInCd(self, hook, target_name);
    }

    /// Streams every Central Directory entry in 4 KiB chunks, invoking
    /// `callback(ctx, &entry)` for each representable entry. Stops cleanly
    /// when `callback` returns `false`. Returns the number of delivered entries.
    pub noinline fn iterateEntries(
        self: *const StreamZipArchive,
        hook: ReadAtHook,
        ctx: ?*anyopaque,
        callback: EntryCallback,
    ) StreamZipError!usize {
        if (self.total_entries == 0) return 0;
        const cd_end = std.math.add(u64, self.central_dir_offset, self.central_dir_size) catch {
            return error.TruncatedArchive;
        };
        if (cd_end > self.eocd_offset or cd_end > hook.file_size) {
            return error.TruncatedArchive;
        }

        var window: [scan_window_bytes]u8 = undefined;
        var reader = ChunkReader.init(hook, self.central_dir_offset, cd_end, &window);
        var entry: StreamZipEntry = .{};
        var delivered: usize = 0;

        for (0..self.total_entries) |_| {
            const parsed = try readNextCdEntry(&reader, &entry);
            if (!parsed.name_fits) continue;
            delivered += 1;
            if (!callback(ctx, &entry)) return delivered;
        }

        return delivered;
    }

    /// Reads and verifies `entry` from `hook` into `out_buf`.
    pub fn readEntryData(
        self: *const StreamZipArchive,
        hook: ReadAtHook,
        entry: *const StreamZipEntry,
        scratch_compressed: []u8,
        out_buf: []u8,
    ) StreamZipError![]const u8 {
        _ = self;
        return readEntryDataImpl(hook, entry, scratch_compressed, out_buf);
    }

    /// Looks up `entry_name` via `findEntryByName` and reads/verifies its data.
    pub fn readEntryByName(
        self: *const StreamZipArchive,
        hook: ReadAtHook,
        entry_name: []const u8,
        scratch_compressed: []u8,
        out_buf: []u8,
    ) StreamZipError![]const u8 {
        const entry = (try self.findEntryByName(hook, entry_name)) orelse return error.EntryNotFound;
        return readEntryDataImpl(hook, &entry, scratch_compressed, out_buf);
    }
};

/// Seeks directly to `entry.local_header_offset`, validates path safety, LFH,
/// size bounds, and zip-bomb ratio, reads payload in bounded 4 KiB chunks
/// (directly into `out_buf` for stored entries or into `scratch_compressed`
/// then `zip_reader.inflateRaw` for DEFLATE), and verifies exact uncompressed
/// size and IEEE CRC-32.
pub noinline fn readEntryData(
    hook: ReadAtHook,
    entry: *const StreamZipEntry,
    scratch_compressed: []u8,
    out_buf: []u8,
) StreamZipError![]const u8 {
    return readEntryDataImpl(hook, entry, scratch_compressed, out_buf);
}

fn readEntryDataImpl(
    hook: ReadAtHook,
    entry: *const StreamZipEntry,
    scratch_compressed: []u8,
    out_buf: []u8,
) StreamZipError![]const u8 {
    if (!isSafeZipPath(entry.name())) return error.UnsafePath;

    if (entry.compressed_size == ZIP64_SENTINEL_32 or
        entry.uncompressed_size == ZIP64_SENTINEL_32 or
        entry.local_header_offset >= ZIP64_SENTINEL_32)
    {
        return error.Zip64Unsupported;
    }

    if (entry.uncompressed_size > max_uncompressed_entry_bytes) {
        return error.ZipBombDetected;
    }

    switch (entry.method) {
        .stored => {
            if (entry.compressed_size != entry.uncompressed_size) {
                return error.SizeMismatch;
            }
        },
        .deflate => {
            if (entry.uncompressed_size > 0) {
                if (entry.compressed_size == 0) return error.ZipBombDetected;
                if (entry.uncompressed_size > zip_bomb_ratio_threshold_bytes and
                    @as(u64, entry.uncompressed_size) > @as(u64, entry.compressed_size) * max_compression_ratio)
                {
                    return error.ZipBombDetected;
                }
            }
        },
        else => return error.UnsupportedMethod,
    }

    if (@as(u64, entry.uncompressed_size) > @as(u64, out_buf.len)) {
        return error.OutputBufferTooSmall;
    }
    if (entry.method == .deflate and @as(u64, entry.compressed_size) > @as(u64, scratch_compressed.len)) {
        return error.ScratchBufferTooSmall;
    }

    var lfh: [30]u8 = undefined;
    try readExact(hook, entry.local_header_offset, &lfh);
    if (readU32Le(&lfh, 0) != LFH_SIG) return error.InvalidArchive;

    const flags = readU16Le(&lfh, 6);
    if ((flags & 0x0001) != 0) return error.UnsupportedMethod;

    const lfh_method = readU16Le(&lfh, 8);
    if (lfh_method != @backingInt(entry.method)) return error.InvalidArchive;

    const lfh_comp_sz = readU32Le(&lfh, 18);
    const lfh_uncomp_sz = readU32Le(&lfh, 22);
    if (lfh_comp_sz == ZIP64_SENTINEL_32 or lfh_uncomp_sz == ZIP64_SENTINEL_32) {
        return error.Zip64Unsupported;
    }
    if ((flags & 0x0008) == 0) {
        if (lfh_comp_sz != entry.compressed_size or lfh_uncomp_sz != entry.uncompressed_size) {
            return error.SizeMismatch;
        }
    }

    const lfh_name_len: u64 = readU16Le(&lfh, 26);
    const lfh_extra_len: u64 = readU16Le(&lfh, 28);
    const header_total: u64 = 30 + lfh_name_len + lfh_extra_len;
    const data_start = std.math.add(u64, entry.local_header_offset, header_total) catch {
        return error.TruncatedArchive;
    };
    const comp_end = std.math.add(u64, data_start, @as(u64, entry.compressed_size)) catch {
        return error.TruncatedArchive;
    };
    if (comp_end > hook.file_size) return error.TruncatedArchive;

    const out_len: usize = @intCast(entry.uncompressed_size);
    const out_slice = out_buf[0..out_len];

    switch (entry.method) {
        .stored => {
            try readChunked(hook, data_start, out_slice);
        },
        .deflate => {
            const comp_len: usize = @intCast(entry.compressed_size);
            const comp_slice = scratch_compressed[0..comp_len];
            try readChunked(hook, data_start, comp_slice);
            const inflated = try inflateRaw(comp_slice, out_slice);
            if (inflated != out_len) return error.SizeMismatch;
        },
        else => return error.UnsupportedMethod,
    }

    if (std.hash.Crc32.hash(out_slice) != entry.crc32) {
        return error.CrcMismatch;
    }
    return out_slice;
}

const EocdInfo = struct {
    eocd_offset: u64,
    central_dir_offset: u64,
    central_dir_size: u64,
    total_entries: u32,
};

noinline fn locateEocd(hook: ReadAtHook) StreamZipError!EocdInfo {
    if (hook.file_size < 22) return error.TruncatedArchive;

    const max_tail = @min(hook.file_size, max_eocd_tail_bytes);
    const search_start = hook.file_size - max_tail;

    var window: [scan_window_bytes]u8 = undefined;
    var win_end: u64 = hook.file_size;

    while (win_end >= search_start + 22) {
        const span = win_end - search_start;
        const chunk_len: usize = @intCast(@min(span, scan_window_bytes));
        const win_start = win_end - @as(u64, chunk_len);
        try readExact(hook, win_start, window[0..chunk_len]);

        if (chunk_len < 22) break;
        var local_pos: usize = chunk_len - 22;
        while (true) {
            const candidate_off = win_start + @as(u64, local_pos);
            if (candidate_off <= hook.file_size - 22 and
                readU32Le(window[0..chunk_len], local_pos) == EOCD_SIG)
            {
                const comment_len: u64 = readU16Le(window[0..chunk_len], local_pos + 20);
                if (hook.file_size - candidate_off - 22 == comment_len) {
                    return parseEocdRecord(window[local_pos .. local_pos + 22], candidate_off);
                }
            }
            if (local_pos == 0) break;
            local_pos -= 1;
        }

        if (win_start == search_start) break;
        win_end = win_start + 21;
    }

    return error.InvalidArchive;
}

fn parseEocdRecord(eocd: []const u8, eocd_offset: u64) StreamZipError!EocdInfo {
    const disk_num = readU16Le(eocd, 4);
    const cd_disk = readU16Le(eocd, 6);
    const disk_entries = readU16Le(eocd, 8);
    const total_entries = readU16Le(eocd, 10);
    const cd_size = readU32Le(eocd, 12);
    const cd_offset = readU32Le(eocd, 16);

    if (disk_num == ZIP64_SENTINEL_16 or
        cd_disk == ZIP64_SENTINEL_16 or
        disk_entries == ZIP64_SENTINEL_16 or
        total_entries == ZIP64_SENTINEL_16 or
        cd_size == ZIP64_SENTINEL_32 or
        cd_offset == ZIP64_SENTINEL_32)
    {
        return error.Zip64Unsupported;
    }

    if (disk_num != 0 or cd_disk != 0) {
        return error.InvalidArchive;
    }

    const cd_end = std.math.add(u64, @as(u64, cd_offset), @as(u64, cd_size)) catch {
        return error.TruncatedArchive;
    };
    if (cd_end > eocd_offset) {
        return error.TruncatedArchive;
    }

    return .{
        .eocd_offset = eocd_offset,
        .central_dir_offset = @as(u64, cd_offset),
        .central_dir_size = @as(u64, cd_size),
        .total_entries = @as(u32, total_entries),
    };
}

noinline fn populateCacheFromCd(hook: ReadAtHook, out: *StreamZipArchive) StreamZipError!void {
    if (out.total_entries == 0) return;

    const cd_end = std.math.add(u64, out.central_dir_offset, out.central_dir_size) catch {
        return error.TruncatedArchive;
    };
    if (cd_end > out.eocd_offset or cd_end > hook.file_size) {
        return error.TruncatedArchive;
    }

    var window: [scan_window_bytes]u8 = undefined;
    var reader = ChunkReader.init(hook, out.central_dir_offset, cd_end, &window);
    var entry: StreamZipEntry = .{};

    for (0..out.total_entries) |_| {
        const parsed = try readNextCdEntry(&reader, &entry);
        if (parsed.is_dir) continue;

        out.total_file_count += 1;
        if (!parsed.name_fits or out.entry_count >= max_cached_entries) {
            out.truncated_entries = true;
            continue;
        }

        out.entries[out.entry_count] = entry;
        out.entry_count += 1;
    }
}

noinline fn findEntryInCd(
    self: *const StreamZipArchive,
    hook: ReadAtHook,
    target_name: []const u8,
) StreamZipError!?StreamZipEntry {
    const cd_end = std.math.add(u64, self.central_dir_offset, self.central_dir_size) catch {
        return error.TruncatedArchive;
    };
    if (cd_end > self.eocd_offset or cd_end > hook.file_size) {
        return error.TruncatedArchive;
    }

    var window: [scan_window_bytes]u8 = undefined;
    var reader = ChunkReader.init(hook, self.central_dir_offset, cd_end, &window);
    var entry: StreamZipEntry = .{};

    for (0..self.total_entries) |_| {
        const parsed = try readNextCdEntry(&reader, &entry);
        if (parsed.name_fits and std.mem.eql(u8, entry.name(), target_name)) {
            return entry;
        }
    }

    return null;
}

const ParsedCdMeta = struct {
    name_fits: bool,
    is_dir: bool,
};

fn readNextCdEntry(reader: *ChunkReader, entry: *StreamZipEntry) StreamZipError!ParsedCdMeta {
    if (reader.remaining() < 46) return error.TruncatedArchive;

    var hdr: [46]u8 = undefined;
    try reader.readExactBytes(&hdr);
    if (readU32Le(&hdr, 0) != CDH_SIG) return error.InvalidArchive;

    const method_raw = readU16Le(&hdr, 10);
    const crc = readU32Le(&hdr, 16);
    const comp_sz = readU32Le(&hdr, 20);
    const uncomp_sz = readU32Le(&hdr, 24);
    const name_len = readU16Le(&hdr, 28);
    const extra_len = readU16Le(&hdr, 30);
    const comment_len = readU16Le(&hdr, 32);
    const disk_start = readU16Le(&hdr, 34);
    const lfh_off = readU32Le(&hdr, 42);

    if (comp_sz == ZIP64_SENTINEL_32 or
        uncomp_sz == ZIP64_SENTINEL_32 or
        lfh_off == ZIP64_SENTINEL_32 or
        disk_start == ZIP64_SENTINEL_16)
    {
        return error.Zip64Unsupported;
    }

    const var_len: u64 = @as(u64, name_len) + @as(u64, extra_len) + @as(u64, comment_len);
    if (var_len > reader.remaining()) return error.TruncatedArchive;
    if (name_len == 0) return error.UnsafePath;

    var name_fits = false;
    var is_dir = false;

    if (name_len <= max_entry_name_len) {
        const nlen: usize = @intCast(name_len);
        try reader.readExactBytes(entry.name_buf[0..nlen]);
        if (nlen < max_entry_name_len) {
            @memset(entry.name_buf[nlen..max_entry_name_len], 0);
        }
        entry.name_len = name_len;
        if (!isSafeZipPath(entry.name())) return error.UnsafePath;

        entry.method = @fromBackingInt(method_raw);
        entry.crc32 = crc;
        entry.compressed_size = comp_sz;
        entry.uncompressed_size = uncomp_sz;
        entry.local_header_offset = @as(u64, lfh_off);
        name_fits = true;
        is_dir = entry.isDirectory();
    } else {
        var validator: StreamingPathValidator = .{};
        var left: usize = @intCast(name_len);
        var chunk: [64]u8 = undefined;
        while (left > 0) {
            const step = @min(left, chunk.len);
            try reader.readExactBytes(chunk[0..step]);
            validator.feed(chunk[0..step]);
            left -= step;
        }
        if (!validator.finish()) return error.UnsafePath;
        is_dir = validator.last_byte == '/';
    }

    try reader.skip(@as(u64, extra_len) + @as(u64, comment_len));
    return .{
        .name_fits = name_fits,
        .is_dir = is_dir,
    };
}

const StreamingPathValidator = struct {
    len: usize = 0,
    seg_len: usize = 0,
    seg_dots: u8 = 0,
    last_byte: u8 = 0,
    valid: bool = true,

    fn feed(self: *StreamingPathValidator, bytes: []const u8) void {
        for (bytes) |c| {
            if (!self.valid) return;
            if (self.len == 0 and c == '/') {
                self.valid = false;
                return;
            }
            if (c == '\\' or c == 0 or c < 0x20 or c == 0x7F) {
                self.valid = false;
                return;
            }
            self.len += 1;
            self.last_byte = c;
            if (c == '/') {
                if (self.seg_len == 2 and self.seg_dots == 2) {
                    self.valid = false;
                    return;
                }
                self.seg_len = 0;
                self.seg_dots = 0;
            } else {
                self.seg_len += 1;
                if (c == '.' and self.seg_dots == self.seg_len - 1 and self.seg_dots < 3) {
                    self.seg_dots += 1;
                }
            }
        }
    }

    fn finish(self: *const StreamingPathValidator) bool {
        if (!self.valid or self.len == 0) return false;
        if (self.seg_len == 2 and self.seg_dots == 2) return false;
        return true;
    }
};

const ChunkReader = struct {
    hook: ReadAtHook,
    limit: u64,
    pos: u64,
    buf: []u8,
    buf_len: usize = 0,
    buf_cursor: usize = 0,

    fn init(hook: ReadAtHook, start: u64, limit: u64, buf: []u8) ChunkReader {
        return .{
            .hook = hook,
            .limit = limit,
            .pos = start,
            .buf = buf,
        };
    }

    fn remaining(self: *const ChunkReader) u64 {
        return if (self.limit >= self.pos) self.limit - self.pos else 0;
    }

    fn refill(self: *ChunkReader) StreamZipError!void {
        const rem = self.remaining();
        if (rem == 0) return error.TruncatedArchive;
        const to_read: usize = @intCast(@min(rem, @as(u64, self.buf.len)));
        try readExact(self.hook, self.pos, self.buf[0..to_read]);
        self.buf_len = to_read;
        self.buf_cursor = 0;
    }

    fn readExactBytes(self: *ChunkReader, dst: []u8) StreamZipError!void {
        var filled: usize = 0;
        while (filled < dst.len) {
            const avail = self.buf_len - self.buf_cursor;
            if (avail == 0) {
                try self.refill();
                continue;
            }
            const take = @min(avail, dst.len - filled);
            @memcpy(dst[filled .. filled + take], self.buf[self.buf_cursor .. self.buf_cursor + take]);
            self.buf_cursor += take;
            self.pos += take;
            filled += take;
        }
    }

    fn skip(self: *ChunkReader, count: u64) StreamZipError!void {
        if (count > self.remaining()) return error.TruncatedArchive;
        const avail: u64 = @as(u64, self.buf_len - self.buf_cursor);
        if (count <= avail) {
            self.buf_cursor += @intCast(count);
            self.pos += count;
        } else {
            self.pos += count;
            self.buf_len = 0;
            self.buf_cursor = 0;
        }
    }
};

fn readChunked(hook: ReadAtHook, start_offset: u64, dst: []u8) StreamZipError!void {
    var done: usize = 0;
    while (done < dst.len) {
        const step = @min(dst.len - done, stream_window_bytes);
        try readExact(hook, start_offset + @as(u64, done), dst[done .. done + step]);
        done += step;
    }
}

fn readExact(hook: ReadAtHook, offset: u64, dst: []u8) StreamZipError!void {
    if (dst.len == 0) return;
    if (offset > hook.file_size or @as(u64, dst.len) > hook.file_size - offset) {
        return error.TruncatedArchive;
    }
    var filled: usize = 0;
    while (filled < dst.len) {
        const n = hook.readAt(offset + @as(u64, filled), dst[filled..]);
        if (n == 0 or n > dst.len - filled) return error.IoError;
        filled += n;
    }
}

const readU16Le = zip_mod.readU16Le;
const readU32Le = zip_mod.readU32Le;

test "stream_zip multi-entry stored and deflate roundtrip via SliceSource" {
    const mime = "application/epub+zip";
    const stored_deflate_payload = [_]u8{
        0x01, 0x05, 0x00, 0xFA, 0xFF, 'h', 'e', 'l', 'l', 'o',
    };
    const items = [_]TestZipItem{
        .{
            .name = "OEBPS/",
            .method = .stored,
            .compressed = "",
            .uncompressed_len = 0,
            .crc32 = 0,
        },
        .{
            .name = "mimetype",
            .method = .stored,
            .compressed = mime,
            .uncompressed_len = mime.len,
            .crc32 = std.hash.Crc32.hash(mime),
        },
        .{
            .name = "OEBPS/rle.txt",
            .method = .deflate,
            .compressed = &fixed_deflate_aaaaa,
            .uncompressed_len = 5,
            .crc32 = std.hash.Crc32.hash("AAAAA"),
        },
        .{
            .name = "OEBPS/hello.txt",
            .method = .deflate,
            .compressed = &stored_deflate_payload,
            .uncompressed_len = 5,
            .crc32 = std.hash.Crc32.hash("hello"),
        },
    };

    var zip_buf: [2048]u8 = undefined;
    const zip_len = buildTestZip(&zip_buf, &items, 0);

    var src = SliceSource.init(zip_buf[0..zip_len]);
    const hook = src.hook();

    var archive: StreamZipArchive = undefined;
    try StreamZipArchive.openInto(hook, &archive);

    try std.testing.expectEqual(@as(u32, 4), archive.total_entries);
    try std.testing.expectEqual(@as(u32, 3), archive.total_file_count);
    try std.testing.expectEqual(@as(usize, 3), archive.entry_count);
    try std.testing.expect(!archive.truncated_entries);

    // Stored entry streams directly into out_buf even with empty scratch_compressed.
    var out_buf: [64]u8 = undefined;
    var empty_scratch: [0]u8 = .{};
    const mime_entry = (try archive.findEntryByName(hook, "mimetype")) orelse return error.TestUnexpectedResult;
    const got_mime = try readEntryData(hook, &mime_entry, &empty_scratch, &out_buf);
    try std.testing.expectEqualStrings(mime, got_mime);

    // Fixed-Huffman DEFLATE entry roundtrip.
    var scratch: [64]u8 = undefined;
    const got_rle = try archive.readEntryByName(hook, "OEBPS/rle.txt", &scratch, &out_buf);
    try std.testing.expectEqualStrings("AAAAA", got_rle);

    // Stored-block DEFLATE entry roundtrip.
    const got_hello = try archive.readEntryByName(hook, "OEBPS/hello.txt", &scratch, &out_buf);
    try std.testing.expectEqualStrings("hello", got_hello);

    // Directory entry lookup and isDirectory().
    const dir_entry = (try archive.findEntryByName(hook, "OEBPS/")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(dir_entry.isDirectory());

    // Missing entry returns null.
    try std.testing.expect((try archive.findEntryByName(hook, "OEBPS/missing.txt")) == null);

    // iterateEntries delivers all 4 entries and supports safe early stop.
    const IterCtx = struct {
        count: usize = 0,
        stop_after: usize = 0,
    };
    const cb = struct {
        fn visit(ctx_ptr: ?*anyopaque, _: *const StreamZipEntry) bool {
            const c: *IterCtx = @ptrCast(@alignCast(ctx_ptr.?));
            c.count += 1;
            return c.stop_after == 0 or c.count < c.stop_after;
        }
    }.visit;

    var full_ctx: IterCtx = .{};
    const full_n = try archive.iterateEntries(hook, &full_ctx, cb);
    try std.testing.expectEqual(@as(usize, 4), full_n);
    try std.testing.expectEqual(@as(usize, 4), full_ctx.count);

    var stop_ctx: IterCtx = .{ .stop_after = 2 };
    const stop_n = try archive.iterateEntries(hook, &stop_ctx, cb);
    try std.testing.expectEqual(@as(usize, 2), stop_n);
    try std.testing.expectEqual(@as(usize, 2), stop_ctx.count);
}

test "stream_zip synthetic sparse 2 GiB archive succeeds with O(1) RAM and < 50 KiB read" {
    const virtual_size: u64 = 2 * 1024 * 1024 * 1024; // 2.0 GiB
    const target_lfh_off: u64 = 2_050_000_000; // > 1.9 GiB (1.909 GiB)
    const entry_count: u16 = 80; // > MAX_CACHED_ENTRIES (64) to exercise CD streaming
    const target_idx: usize = 75;
    const target_name = "manga/page_0075.txt";

    // Build real LFH + fixed-Huffman DEFLATE payload ("AAAAA") at > 1.9 GiB.
    var lfh_region: [30 + target_name.len + fixed_deflate_aaaaa.len]u8 = @splat(0);
    const target_crc = std.hash.Crc32.hash("AAAAA");
    std.mem.writeInt(u32, lfh_region[0..4], LFH_SIG, .little);
    std.mem.writeInt(u16, lfh_region[8..10], @backingInt(CompressionMethod.deflate), .little);
    std.mem.writeInt(u32, lfh_region[14..18], target_crc, .little);
    std.mem.writeInt(u32, lfh_region[18..22], fixed_deflate_aaaaa.len, .little);
    std.mem.writeInt(u32, lfh_region[22..26], 5, .little);
    std.mem.writeInt(u16, lfh_region[26..28], target_name.len, .little);
    @memcpy(lfh_region[30 .. 30 + target_name.len], target_name);
    @memcpy(lfh_region[30 + target_name.len ..], &fixed_deflate_aaaaa);

    // Build real Central Directory for 80 entries right before EOCD at EOF.
    const rec_len: usize = 46 + target_name.len; // 65 bytes per entry
    const cd_size: usize = @as(usize, entry_count) * rec_len; // 5200 bytes
    var cd_region: [cd_size]u8 = @splat(0);
    var name_tmp: [target_name.len]u8 = undefined;

    for (0..entry_count) |i| {
        const off = i * rec_len;
        _ = std.fmt.bufPrint(&name_tmp, "manga/page_{d:0>4}.txt", .{i}) catch unreachable;
        std.mem.writeInt(u32, cd_region[off..][0..4], CDH_SIG, .little);
        std.mem.writeInt(u16, cd_region[off + 10 ..][0..2], @backingInt(CompressionMethod.deflate), .little);
        std.mem.writeInt(u32, cd_region[off + 16 ..][0..4], target_crc, .little);
        std.mem.writeInt(u32, cd_region[off + 20 ..][0..4], fixed_deflate_aaaaa.len, .little);
        std.mem.writeInt(u32, cd_region[off + 24 ..][0..4], 5, .little);
        std.mem.writeInt(u16, cd_region[off + 28 ..][0..2], target_name.len, .little);
        const lfh_pos: u32 = if (i == target_idx) @intCast(target_lfh_off) else @intCast(i * 64);
        std.mem.writeInt(u32, cd_region[off + 42 ..][0..4], lfh_pos, .little);
        @memcpy(cd_region[off + 46 .. off + 46 + target_name.len], &name_tmp);
    }

    const eocd_off: u64 = virtual_size - 22;
    const cd_off: u64 = eocd_off - @as(u64, cd_size);
    var eocd_region: [22]u8 = @splat(0);
    std.mem.writeInt(u32, eocd_region[0..4], EOCD_SIG, .little);
    std.mem.writeInt(u16, eocd_region[8..10], entry_count, .little);
    std.mem.writeInt(u16, eocd_region[10..12], entry_count, .little);
    std.mem.writeInt(u32, eocd_region[12..16], @intCast(cd_size), .little);
    std.mem.writeInt(u32, eocd_region[16..20], @intCast(cd_off), .little);

    const Sparse2GiB = struct {
        lfh_off: u64,
        lfh_bytes: []const u8,
        cd_off: u64,
        cd_bytes: []const u8,
        eocd_off: u64,
        eocd_bytes: []const u8,
        bytes_read: u64 = 0,
        read_calls: u64 = 0,

        fn overlay(dst: []u8, req_off: u64, reg_off: u64, reg_bytes: []const u8) void {
            const req_end = req_off + @as(u64, dst.len);
            const reg_end = reg_off + @as(u64, reg_bytes.len);
            if (req_end <= reg_off or req_off >= reg_end) return;
            const start = @max(req_off, reg_off);
            const end = @min(req_end, reg_end);
            const dst_i: usize = @intCast(start - req_off);
            const src_i: usize = @intCast(start - reg_off);
            const n: usize = @intCast(end - start);
            @memcpy(dst[dst_i .. dst_i + n], reg_bytes[src_i .. src_i + n]);
        }

        fn readAt(ctx: ?*anyopaque, offset: u64, dst: []u8) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return 0));
            @memset(dst, 0);
            overlay(dst, offset, self.lfh_off, self.lfh_bytes);
            overlay(dst, offset, self.cd_off, self.cd_bytes);
            overlay(dst, offset, self.eocd_off, self.eocd_bytes);
            self.bytes_read += dst.len;
            self.read_calls += 1;
            return dst.len;
        }
    };

    var sparse = Sparse2GiB{
        .lfh_off = target_lfh_off,
        .lfh_bytes = &lfh_region,
        .cd_off = cd_off,
        .cd_bytes = &cd_region,
        .eocd_off = eocd_off,
        .eocd_bytes = &eocd_region,
    };
    const hook = ReadAtHook{
        .ctx = @ptrCast(&sparse),
        .file_size = virtual_size,
        .read_at = Sparse2GiB.readAt,
    };

    var archive: StreamZipArchive = undefined;
    try StreamZipArchive.openInto(hook, &archive);

    try std.testing.expectEqual(@as(u32, entry_count), archive.total_entries);
    try std.testing.expectEqual(@as(usize, max_cached_entries), archive.entry_count);
    try std.testing.expect(archive.truncated_entries);
    try std.testing.expectEqual(cd_off, archive.central_dir_offset);

    // Entry #75 is past the 64-entry cache; must be found via streaming CD scan.
    try std.testing.expect(archive.findCachedEntry(target_name) == null);
    const entry = (try archive.findEntryByName(hook, target_name)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(target_lfh_off, entry.local_header_offset);

    var scratch: [32]u8 = undefined;
    var out_buf: [16]u8 = undefined;
    const got = try readEntryData(hook, &entry, &scratch, &out_buf);
    try std.testing.expectEqualStrings("AAAAA", got);

    // Total bytes read across openInto + findEntryByName + readEntryData < 50 KiB
    // (1024B EOCD + 5200B CD open + 5120B CD seek to #75 + 30B LFH + 4B compressed = 11,378B in 14 reads).
    try std.testing.expectEqual(@as(u64, 11_378), sparse.bytes_read);
    try std.testing.expectEqual(@as(u64, 14), sparse.read_calls);
    try std.testing.expect(sparse.bytes_read < 50 * 1024);
}

test "stream_zip sliding 4 KiB EOCD window handles > 4 KiB archive comment" {
    const body = "sliding window ok";
    const items = [_]TestZipItem{
        .{
            .name = "note.txt",
            .method = .stored,
            .compressed = body,
            .uncompressed_len = body.len,
            .crc32 = std.hash.Crc32.hash(body),
        },
    };

    var zip_buf: [12 * 1024]u8 = undefined;
    // Comment of 8200 bytes forces >= 3 backward 4 KiB window reads across boundaries.
    const zip_len = buildTestZip(&zip_buf, &items, 8200);
    var src = SliceSource.init(zip_buf[0..zip_len]);
    const hook = src.hook();

    var archive: StreamZipArchive = undefined;
    try StreamZipArchive.openInto(hook, &archive);
    try std.testing.expectEqual(@as(u32, 1), archive.total_entries);

    var out: [32]u8 = undefined;
    var empty_scratch: [0]u8 = .{};
    const got = try archive.readEntryByName(hook, "note.txt", &empty_scratch, &out);
    try std.testing.expectEqualStrings(body, got);
}

test "stream_zip rejects corrupt CRC, truncated CD, ZIP64 sentinel, path traversal, and zip-bomb" {
    const body = "integrity";
    const good_crc = std.hash.Crc32.hash(body);

    // 1. Corrupt CRC rejected with CrcMismatch.
    {
        const items = [_]TestZipItem{.{
            .name = "ok.txt",
            .method = .stored,
            .compressed = body,
            .uncompressed_len = body.len,
            .crc32 = good_crc ^ 0x0000_0001,
        }};
        var buf: [512]u8 = undefined;
        const len = buildTestZip(&buf, &items, 0);
        var src = SliceSource.init(buf[0..len]);
        var archive: StreamZipArchive = undefined;
        try StreamZipArchive.openInto(src.hook(), &archive);
        var out: [32]u8 = undefined;
        var scratch: [0]u8 = .{};
        try std.testing.expectError(
            error.CrcMismatch,
            archive.readEntryByName(src.hook(), "ok.txt", &scratch, &out),
        );
    }

    // 2. Truncated Central Directory rejected with TruncatedArchive.
    {
        const items = [_]TestZipItem{.{
            .name = "ok.txt",
            .method = .stored,
            .compressed = body,
            .uncompressed_len = body.len,
            .crc32 = good_crc,
        }};
        var buf: [512]u8 = undefined;
        const len = buildTestZip(&buf, &items, 0);
        const eocd_pos = len - 22;
        // Shrink declared cd_size so CDH is truncated mid-header.
        std.mem.writeInt(u32, buf[eocd_pos + 12 ..][0..4], 20, .little);
        var src = SliceSource.init(buf[0..len]);
        var archive: StreamZipArchive = undefined;
        try std.testing.expectError(error.TruncatedArchive, StreamZipArchive.openInto(src.hook(), &archive));

        // Overflowing cd_offset pointing past EOCD also rejected.
        std.mem.writeInt(u32, buf[eocd_pos + 12 ..][0..4], 64, .little);
        std.mem.writeInt(u32, buf[eocd_pos + 16 ..][0..4], @intCast(eocd_pos), .little);
        try std.testing.expectError(error.TruncatedArchive, StreamZipArchive.openInto(src.hook(), &archive));
    }

    // 3. ZIP64 sentinels (0xFFFF and 0xFFFF_FFFF) rejected with Zip64Unsupported.
    {
        var eocd_only: [22]u8 = @splat(0);
        std.mem.writeInt(u32, eocd_only[0..4], EOCD_SIG, .little);
        std.mem.writeInt(u16, eocd_only[10..12], ZIP64_SENTINEL_16, .little);
        var src1 = SliceSource.init(&eocd_only);
        var archive: StreamZipArchive = undefined;
        try std.testing.expectError(error.Zip64Unsupported, StreamZipArchive.openInto(src1.hook(), &archive));

        std.mem.writeInt(u16, eocd_only[10..12], 1, .little);
        std.mem.writeInt(u32, eocd_only[16..20], ZIP64_SENTINEL_32, .little);
        var src2 = SliceSource.init(&eocd_only);
        try std.testing.expectError(error.Zip64Unsupported, StreamZipArchive.openInto(src2.hook(), &archive));

        // CDH local_header_offset == 0xFFFF_FFFF sentinel rejected.
        const items = [_]TestZipItem{.{
            .name = "z64.txt",
            .method = .stored,
            .compressed = body,
            .uncompressed_len = body.len,
            .crc32 = good_crc,
        }};
        var buf: [512]u8 = undefined;
        const len = buildTestZip(&buf, &items, 0);
        const eocd_pos = len - 22;
        const cd_off = readU32Le(&buf, eocd_pos + 16);
        std.mem.writeInt(u32, buf[cd_off + 42 ..][0..4], ZIP64_SENTINEL_32, .little);
        var src3 = SliceSource.init(buf[0..len]);
        try std.testing.expectError(error.Zip64Unsupported, StreamZipArchive.openInto(src3.hook(), &archive));
    }

    // 4. Path traversal (`../evil`) rejected at openInto, findEntryByName, and readEntryData.
    {
        const items = [_]TestZipItem{.{
            .name = "../evil",
            .method = .stored,
            .compressed = body,
            .uncompressed_len = body.len,
            .crc32 = good_crc,
        }};
        var buf: [512]u8 = undefined;
        const len = buildTestZip(&buf, &items, 0);
        var src = SliceSource.init(buf[0..len]);
        var archive: StreamZipArchive = undefined;
        try std.testing.expectError(error.UnsafePath, StreamZipArchive.openInto(src.hook(), &archive));

        var empty_archive: StreamZipArchive = .{};
        try std.testing.expectError(error.UnsafePath, empty_archive.findEntryByName(src.hook(), "../evil"));

        var bad_entry = StreamZipEntry{
            .name_len = 7,
            .method = .stored,
            .compressed_size = 1,
            .uncompressed_size = 1,
        };
        @memcpy(bad_entry.name_buf[0..7], "../evil");
        var out: [8]u8 = undefined;
        var scratch: [8]u8 = undefined;
        try std.testing.expectError(error.UnsafePath, readEntryData(src.hook(), &bad_entry, &scratch, &out));
    }

    // 5. Zip-bomb ratio (> 100x above 64 KiB) and oversized uncompressed_size rejected.
    {
        var dummy_data: [64]u8 = @splat(0);
        var src = SliceSource.init(&dummy_data);
        var out: [16]u8 = undefined;
        var scratch: [16]u8 = undefined;

        var bomb_ratio = StreamZipEntry{
            .name_len = 8,
            .method = .deflate,
            .compressed_size = 100,
            .uncompressed_size = 128 * 1024, // 1310x > 100x
            .local_header_offset = 0,
        };
        @memcpy(bomb_ratio.name_buf[0..8], "bomb.bin");
        try std.testing.expectError(error.ZipBombDetected, readEntryData(src.hook(), &bomb_ratio, &scratch, &out));
        try std.testing.expectEqual(@as(u64, 0), src.bytes_read);

        var bomb_huge = StreamZipEntry{
            .name_len = 8,
            .method = .deflate,
            .compressed_size = 200_000,
            .uncompressed_size = max_uncompressed_entry_bytes + 1,
            .local_header_offset = 0,
        };
        @memcpy(bomb_huge.name_buf[0..8], "huge.bin");
        try std.testing.expectError(error.ZipBombDetected, readEntryData(src.hook(), &bomb_huge, &scratch, &out));

        // Scratch buffer too small for DEFLATE compressed payload rejected cleanly.
        var small_scratch_entry = StreamZipEntry{
            .name_len = 5,
            .method = .deflate,
            .compressed_size = 32,
            .uncompressed_size = 16,
            .local_header_offset = 0,
        };
        @memcpy(small_scratch_entry.name_buf[0..5], "a.txt");
        try std.testing.expectError(
            error.ScratchBufferTooSmall,
            readEntryData(src.hook(), &small_scratch_entry, &scratch, &out),
        );
    }
}

test "stream_zip 4096-entry virtual archive O(1)-RAM lookup and iteration" {
    const total: u16 = 4096;
    const max_name_len: usize = 16; // "p/img_000000.jpg"
    const rec_len: usize = 46 + max_name_len; // 62 bytes
    const cd_size: u64 = @as(u64, total) * @as(u64, rec_len);
    const cd_off: u64 = 1024 * 1024;
    const eocd_off: u64 = cd_off + cd_size;
    const file_size: u64 = eocd_off + 22;

    const Synth4096 = struct {
        fn readAt(_: ?*anyopaque, offset: u64, dst: []u8) usize {
            var eocd: [22]u8 = @splat(0);
            std.mem.writeInt(u32, eocd[0..4], EOCD_SIG, .little);
            std.mem.writeInt(u16, eocd[8..10], total, .little);
            std.mem.writeInt(u16, eocd[10..12], total, .little);
            std.mem.writeInt(u32, eocd[12..16], @intCast(cd_size), .little);
            std.mem.writeInt(u32, eocd[16..20], @intCast(cd_off), .little);

            for (dst, 0..) |*byte, i| {
                const pos = offset + @as(u64, i);
                if (pos >= eocd_off and pos < file_size) {
                    byte.* = eocd[@intCast(pos - eocd_off)];
                } else if (pos >= cd_off and pos < eocd_off) {
                    const rel = pos - cd_off;
                    const idx: usize = @intCast(rel / rec_len);
                    const in_rec: usize = @intCast(rel % rec_len);
                    var rec: [rec_len]u8 = @splat(0);
                    std.mem.writeInt(u32, rec[0..4], CDH_SIG, .little);
                    std.mem.writeInt(u16, rec[28..30], max_name_len, .little);
                    std.mem.writeInt(u32, rec[42..46], @intCast(idx * 64), .little);
                    _ = std.fmt.bufPrint(rec[46..rec_len], "p/img_{d:0>6}.jpg", .{idx}) catch unreachable;
                    byte.* = rec[in_rec];
                } else {
                    byte.* = 0;
                }
            }
            return dst.len;
        }
    };

    const hook = ReadAtHook{
        .ctx = null,
        .file_size = file_size,
        .read_at = Synth4096.readAt,
    };

    var archive: StreamZipArchive = undefined;
    try StreamZipArchive.openInto(hook, &archive);
    try std.testing.expectEqual(@as(u32, total), archive.total_entries);
    try std.testing.expectEqual(@as(u32, total), archive.total_file_count);
    try std.testing.expectEqual(@as(usize, max_cached_entries), archive.entry_count);
    try std.testing.expect(archive.truncated_entries);

    const last = (try archive.findEntryByName(hook, "p/img_004095.jpg")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 4095 * 64), last.local_header_offset);

    const Counter = struct {
        n: usize = 0,
        fn visit(ctx: ?*anyopaque, _: *const StreamZipEntry) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.n += 1;
            return true;
        }
    };
    var counter: Counter = .{};
    const visited = try archive.iterateEntries(hook, &counter, Counter.visit);
    try std.testing.expectEqual(@as(usize, total), visited);
    try std.testing.expectEqual(@as(usize, total), counter.n);
}

const TestZipItem = struct {
    name: []const u8,
    method: CompressionMethod = .stored,
    compressed: []const u8,
    uncompressed_len: u32,
    crc32: u32,
};

fn buildTestZip(buf: []u8, items: []const TestZipItem, comment_len: u16) usize {
    var lfh_offsets: [16]u32 = @splat(0);
    var p: usize = 0;

    for (items, 0..) |item, idx| {
        lfh_offsets[idx] = @intCast(p);
        @memset(buf[p .. p + 30], 0);
        std.mem.writeInt(u32, buf[p..][0..4], LFH_SIG, .little);
        std.mem.writeInt(u16, buf[p + 8 ..][0..2], @backingInt(item.method), .little);
        std.mem.writeInt(u32, buf[p + 14 ..][0..4], item.crc32, .little);
        std.mem.writeInt(u32, buf[p + 18 ..][0..4], @intCast(item.compressed.len), .little);
        std.mem.writeInt(u32, buf[p + 22 ..][0..4], item.uncompressed_len, .little);
        std.mem.writeInt(u16, buf[p + 26 ..][0..2], @intCast(item.name.len), .little);
        p += 30;
        @memcpy(buf[p .. p + item.name.len], item.name);
        p += item.name.len;
        @memcpy(buf[p .. p + item.compressed.len], item.compressed);
        p += item.compressed.len;
    }

    const cd_off: u32 = @intCast(p);
    for (items, 0..) |item, idx| {
        @memset(buf[p .. p + 46], 0);
        std.mem.writeInt(u32, buf[p..][0..4], CDH_SIG, .little);
        std.mem.writeInt(u16, buf[p + 10 ..][0..2], @backingInt(item.method), .little);
        std.mem.writeInt(u32, buf[p + 16 ..][0..4], item.crc32, .little);
        std.mem.writeInt(u32, buf[p + 20 ..][0..4], @intCast(item.compressed.len), .little);
        std.mem.writeInt(u32, buf[p + 24 ..][0..4], item.uncompressed_len, .little);
        std.mem.writeInt(u16, buf[p + 28 ..][0..2], @intCast(item.name.len), .little);
        std.mem.writeInt(u32, buf[p + 42 ..][0..4], lfh_offsets[idx], .little);
        p += 46;
        @memcpy(buf[p .. p + item.name.len], item.name);
        p += item.name.len;
    }
    const cd_size: u32 = @as(u32, @intCast(p)) - cd_off;

    @memset(buf[p .. p + 22], 0);
    std.mem.writeInt(u32, buf[p..][0..4], EOCD_SIG, .little);
    std.mem.writeInt(u16, buf[p + 8 ..][0..2], @intCast(items.len), .little);
    std.mem.writeInt(u16, buf[p + 10 ..][0..2], @intCast(items.len), .little);
    std.mem.writeInt(u32, buf[p + 12 ..][0..4], cd_size, .little);
    std.mem.writeInt(u32, buf[p + 16 ..][0..4], cd_off, .little);
    std.mem.writeInt(u16, buf[p + 20 ..][0..2], comment_len, .little);
    p += 22;

    if (comment_len > 0) {
        @memset(buf[p .. p + comment_len], 'C');
        p += comment_len;
    }
    return p;
}

// Fixed-Huffman raw DEFLATE stream: literal 'A' + (len=4, dist=1) -> "AAAAA".
const fixed_deflate_aaaaa = [_]u8{
    0b0111_0011,
    0b0000_0100,
    0b0000_0001,
    0b0000_0000,
};
