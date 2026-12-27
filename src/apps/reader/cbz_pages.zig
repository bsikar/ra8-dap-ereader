//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap CBZ / manga page renderer binding for the E-Reader reading view.
//! Streams the active spread through a host `CbzPageLoaderHook` (SD) or the
//! resident `BookLoaderHook` archive, then decodes and dithers it into the
//! page rect via `cbz_decoder.loadAndCompositeSpread`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const cbz_mod = @import("cbz_adapter.zig");
const decoder = @import("cbz_decoder.zig");
const zip_mod = @import("zip_reader.zig");

pub const CbzPageLoaderHook = decoder.CbzPageLoaderHook;
pub const DecodeError = decoder.DecodeError;

/// Draws fixed-layout page pixels into `page_rect`; returns true when the page was drawn.
pub const ImagePageHook = struct {
    ctx: *anyopaque,
    draw_fn: *const fn (ctx: *anyopaque, surf: *ui_gfx.Surface, page_rect: ui_gfx.Rect) bool,

    pub fn draw(self: ImagePageHook, surf: *ui_gfx.Surface, page_rect: ui_gfx.Rect) bool {
        return self.draw_fn(self.ctx, surf, page_rect);
    }
};

/// Caller-owned SDRAM decode scratch (must not alias the resident book archive).
/// `io_scratch` >= largest uncompressed page entry, `gray8_scratch` >= src_w * src_h,
/// `decode_scratch` >= PNG `h * (1 + w * bpp)` (may be empty for JPEG/PGM-only books).
pub const CbzRenderBuffers = struct {
    io_scratch: []u8,
    gray8_scratch: []u8,
    decode_scratch: []u8 = &.{},
    dither: decoder.DitherMode = .bayer4x4,
};

pub const CbzPageRenderer = struct {
    loader: ?CbzPageLoaderHook = null,
    resident_archive: []const u8 = &.{},
    bufs: ?CbzRenderBuffers = null,
    last_error: ?DecodeError = null,
    pages_drawn: u32 = 0,

    /// Explicit host loader if attached, else a loader over `resident_archive`.
    pub fn effectiveLoader(self: *CbzPageRenderer) ?CbzPageLoaderHook {
        if (self.loader) |l| return l;
        if (self.resident_archive.len == 0) return null;
        return .{ .ctx = self, .read_entry = readResident };
    }

    /// Decodes spread `spread_idx` of `cbz` (RTL/LTR + gutter crop) into `rect` on `surf`.
    pub noinline fn renderSpread(self: *CbzPageRenderer, cbz: *const cbz_mod.CbzAdapter, spread_idx: usize, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) bool {
        const bufs = self.bufs orelse return false;
        const hook = self.effectiveLoader() orelse return false;
        const slot = cbz.spreadAt(spread_idx) orelse return false;
        const p0 = &cbz.pages[slot.primary_page];
        const secondary: ?decoder.SpreadPageRef = if (slot.secondary_page) |si|
            .{ .entry_offset = cbz.pages[si].archive_offset, .compressed_size = cbz.pages[si].compressed_size }
        else
            null;
        decoder.loadAndCompositeSpread(
            hook,
            .{ .entry_offset = p0.archive_offset, .compressed_size = p0.compressed_size },
            secondary,
            surf,
            rect,
            bufs.io_scratch,
            bufs.gray8_scratch,
            bufs.decode_scratch,
            .{ .rtl = cbz.rtl, .gutter_crop_pct = slot.gutter_crop_pct, .dither = bufs.dither },
        ) catch |err| {
            self.last_error = err;
            return false;
        };
        self.last_error = null;
        self.pages_drawn +|= 1;
        return true;
    }

    fn readResident(ctx: ?*anyopaque, entry_offset: u64, compressed_size: u32, dst: []u8) DecodeError![]const u8 {
        const self: *CbzPageRenderer = @ptrCast(@alignCast(ctx orelse return error.IoFailed));
        return readLocalEntry(self.resident_archive, entry_offset, compressed_size, dst);
    }
};

/// Extracts the ZIP local-file entry at `entry_offset` (stored or deflate) into `dst`.
/// `compressed_size` comes from the central directory (data-descriptor safe). SD hosts
/// may pass a window read from the file starting at the local header with offset 0.
pub noinline fn readLocalEntry(archive: []const u8, entry_offset: u64, compressed_size: u32, dst: []u8) DecodeError![]const u8 {
    if (entry_offset > archive.len or archive.len - entry_offset < 30) return error.TruncatedInput;
    const lfh = archive[@intCast(entry_offset)..];
    if (std.mem.readInt(u32, lfh[0..4], .little) != 0x0403_4b50) return error.IoFailed;
    const method = std.mem.readInt(u16, lfh[8..10], .little);
    const data_start: u64 = 30 + @as(u64, std.mem.readInt(u16, lfh[26..28], .little)) + std.mem.readInt(u16, lfh[28..30], .little);
    if (data_start + compressed_size > lfh.len) return error.TruncatedInput;
    const payload = lfh[@intCast(data_start)..][0..compressed_size];
    switch (method) {
        0 => {
            if (payload.len > dst.len) return error.BufferTooSmall;
            @memcpy(dst[0..payload.len], payload);
            return dst[0..payload.len];
        },
        8 => {
            const n = zip_mod.inflateRaw(payload, dst) catch |err| return switch (err) {
                error.OutputBufferTooSmall => error.BufferTooSmall,
                else => error.InvalidDeflate,
            };
            return dst[0..n];
        },
        else => return error.UnsupportedFormat,
    }
}

/// Populates `cbz` with all supported image entries from a resident CBZ ZIP archive.
pub noinline fn indexCbzArchive(cbz: *cbz_mod.CbzAdapter, archive_bytes: []const u8) bool {
    const cd = zip_mod.inspectCentralDir(archive_bytes) catch return false;
    cbz.reset();
    var cur: u64 = cd.central_dir_offset;
    const cd_end: u64 = @as(u64, cd.central_dir_offset) + @as(u64, cd.central_dir_size);
    var seen: u32 = 0;
    while (cur + 46 <= cd_end and seen < cd.total_records) : (seen += 1) {
        const idx: usize = @intCast(cur);
        if (std.mem.readInt(u32, archive_bytes[idx..][0..4], .little) != 0x0201_4b50) break;
        const comp_sz = std.mem.readInt(u32, archive_bytes[idx + 20 ..][0..4], .little);
        const name_len: u64 = std.mem.readInt(u16, archive_bytes[idx + 28 ..][0..2], .little);
        const extra_len: u64 = std.mem.readInt(u16, archive_bytes[idx + 30 ..][0..2], .little);
        const cmt_len: u64 = std.mem.readInt(u16, archive_bytes[idx + 32 ..][0..2], .little);
        const lfh_off = std.mem.readInt(u32, archive_bytes[idx + 42 ..][0..4], .little);
        const rec_end = cur + 46 + name_len + extra_len + cmt_len;
        if (rec_end > cd_end) break;
        const name = archive_bytes[idx + 46 .. idx + 46 + @as(usize, @intCast(name_len))];
        cur = rec_end;
        if (name.len > 0 and name[name.len - 1] != '/' and isSupportedImageName(name)) {
            cbz.addPage(name, lfh_off, comp_sz, 0, 0) catch break;
        }
    }
    return true;
}

/// Returns true only for image extensions decoded by `cbz_decoder.zig` (JPEG, PNG, PGM P5).
pub fn isSupportedImageName(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const ext = name[dot..];
    for ([_][]const u8{ ".jpg", ".jpeg", ".png", ".pgm" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

const TEST_PGM = "P5\n4 4\n255\n\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";

fn testLfh(comptime method: u16, comptime name: []const u8, comptime payload: []const u8) [30 + name.len + payload.len]u8 {
    var out: [30 + name.len + payload.len]u8 = @splat(0);
    std.mem.writeInt(u32, out[0..4], 0x0403_4b50, .little);
    std.mem.writeInt(u16, out[8..10], method, .little);
    std.mem.writeInt(u16, out[26..28], name.len, .little);
    @memcpy(out[30..][0..name.len], name);
    @memcpy(out[30 + name.len ..][0..payload.len], payload);
    return out;
}

test "cbz_pages readLocalEntry: stored, deflate stored-block, and fault injection" {
    var dst: [64]u8 = undefined;
    const stored = comptime testLfh(0, "p1.pgm", TEST_PGM);
    try std.testing.expectEqualSlices(u8, TEST_PGM, try readLocalEntry(&stored, 0, TEST_PGM.len, &dst));

    const n: u16 = TEST_PGM.len;
    const defl = [_]u8{ 0x01, @truncate(n), @truncate(n >> 8), @truncate(~n), @truncate(~n >> 8) } ++ TEST_PGM.*;
    const pad = [_]u8{ 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA };
    const deflated = comptime pad ++ testLfh(8, "p2.pgm", &defl);
    try std.testing.expectEqualSlices(u8, TEST_PGM, try readLocalEntry(&deflated, pad.len, defl.len, &dst));

    try std.testing.expectError(error.BufferTooSmall, readLocalEntry(&stored, 0, TEST_PGM.len, dst[0..4]));
    try std.testing.expectError(error.TruncatedInput, readLocalEntry(&stored, 0, TEST_PGM.len + 1, &dst));
    try std.testing.expectError(error.TruncatedInput, readLocalEntry(&stored, stored.len, 0, &dst));
    try std.testing.expectError(error.IoFailed, readLocalEntry(&(pad ++ stored), 0, 1, &dst));
    const bad_method = comptime testLfh(12, "p.pgm", TEST_PGM);
    try std.testing.expectError(error.UnsupportedFormat, readLocalEntry(&bad_method, 0, TEST_PGM.len, &dst));
}

test "cbz_pages renderer: mock SD loader spread, resident archive fallback, and unbound/failed states" {
    const MockSd = struct {
        calls: u32 = 0,
        fn read(ctx: ?*anyopaque, _: u64, _: u32, dst: []u8) DecodeError![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (dst.len < TEST_PGM.len) return error.BufferTooSmall;
            @memcpy(dst[0..TEST_PGM.len], TEST_PGM);
            return dst[0..TEST_PGM.len];
        }
    };
    var cbz = cbz_mod.CbzAdapter.init(true);
    try cbz.addPage("p0.pgm", 0, TEST_PGM.len, 0, 0);
    try cbz.addPage("p1.pgm", 0, TEST_PGM.len, 0, 0);
    try cbz.addPage("p2.pgm", 0, TEST_PGM.len, 0, 0);

    var px: [64 * 32]u8 = undefined;
    var surf = ui_gfx.Surface.init(64, 64, &px, .gray4);
    var io: [256]u8 = undefined;
    var g8: [256]u8 = undefined;
    var r = CbzPageRenderer{};
    try std.testing.expect(!r.renderSpread(&cbz, 0, &surf, surf.bounds()));

    var sd = MockSd{};
    r.loader = .{ .ctx = &sd, .read_entry = MockSd.read };
    r.bufs = .{ .io_scratch = &io, .gray8_scratch = &g8 };
    @memset(&px, 0xFF);
    try std.testing.expect(r.renderSpread(&cbz, 1, &surf, surf.bounds()));
    try std.testing.expectEqual(@as(u32, 2), sd.calls);
    try std.testing.expect(std.mem.indexOfScalar(u8, &px, 0x00) != null);
    try std.testing.expect(!r.renderSpread(&cbz, 99, &surf, surf.bounds()));

    // Resident archive fallback (no host loader).
    const archive = comptime testLfh(0, "p0.pgm", TEST_PGM);
    r.loader = null;
    r.resident_archive = &archive;
    @memset(&px, 0xFF);
    try std.testing.expect(r.renderSpread(&cbz, 0, &surf, surf.bounds()));
    try std.testing.expect(std.mem.indexOfScalar(u8, &px, 0x00) != null);
    try std.testing.expectEqual(@as(u32, 2), r.pages_drawn);

    // Decode scratch too small surfaces an error instead of drawing.
    r.bufs = .{ .io_scratch = io[0..8], .gray8_scratch = &g8 };
    try std.testing.expect(!r.renderSpread(&cbz, 0, &surf, surf.bounds()));
    try std.testing.expect(r.last_error != null);
}
