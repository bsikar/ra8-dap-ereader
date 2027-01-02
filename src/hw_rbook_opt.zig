//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding glue for:
//! - Streaming multi-GB `.EPUB`/`.CBZ` reads (`stream_zip` over `sd_storage.readFileRange`)
//! - Native O(1) `.RBOOK` reader (`board.rbook_format.RbookReader` + `gray4` direct blit)
//! - Destructive `.CBZ`/fixed-layout `.EPUB` -> `.RBOOK` optimizer (`FilesApp.setOptimizeHook`)
//!   with `~OPTxxxx.TMP` staging, full `verifyRbook` read-back CRC verification, and atomic swap.
//! All heavy helpers are `noinline` so CPU0 stack remains well within 32 KiB `MSPLIM`.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const board = @import("board");
const app_hooks = @import("hw_app_hooks.zig");
const media = @import("hw_media_hooks.zig");

const rbook = board.rbook_format;
const assets_cache = board.linker_contract.sdram_app_assets_cache;

/// Non-aliasing SDRAM scratch windows in `SDRAM_APP_ASSETS_CACHE` after app scratch.
/// Eliminates the `sdram_rbook_io` aliasing hazard by giving streaming EPUB/CBZ its own
/// dedicated `sdram_stream_zip_io` window, and reclaims 6.0 MiB of the previously stranded
/// 8.53 MiB SDRAM tail for an 8-slot decoded `gray4` page cache (`N+1`/`N-1` instant flips).
pub const sdram_rbook_page_base: usize = app_hooks.sdram_app_scratch_end;
pub const sdram_rbook_page_size: usize = 1024 * 1024;
pub const sdram_rbook_scratch_base: usize = sdram_rbook_page_base + sdram_rbook_page_size;
pub const sdram_rbook_scratch_size: usize = 1024 * 1024;
pub const sdram_rbook_io_base: usize = sdram_rbook_scratch_base + sdram_rbook_scratch_size;
pub const sdram_rbook_io_size: usize = 1024 * 1024;
pub const sdram_stream_zip_io_base: usize = sdram_rbook_io_base + sdram_rbook_io_size;
pub const sdram_stream_zip_io_size: usize = 1024 * 1024;
pub const sdram_rbook_meta_base: usize = sdram_stream_zip_io_base + sdram_stream_zip_io_size;
pub const sdram_rbook_meta_size: usize = 256 * 1024;
pub const sdram_page_cache_slot_bytes: usize = 768 * 1024;
pub const sdram_page_cache_slots: usize = 6;
pub const sdram_page_cache_base: usize = sdram_rbook_meta_base + sdram_rbook_meta_size;
pub const sdram_page_cache_size: usize = sdram_page_cache_slots * sdram_page_cache_slot_bytes;
pub const sdram_rbook_end: usize = sdram_page_cache_base + sdram_page_cache_size;

pub const max_opt_pages: usize = 1024;
pub const max_opt_path_len: usize = 256;

/// Compute `.RBOOK` header flags from source archive type and parsed OPF RTL progression.
pub fn resolveRbookFlags(is_cbz: bool, opf_rtl: bool) u16 {
    return rbook.FLAG_IMAGE_PAGES | rbook.FLAG_CRC_STORED | (if (is_cbz or opf_rtl) rbook.FLAG_RTL else 0);
}

/// Inspect `META-INF/container.xml` and the root OPF inside an open streaming EPUB
/// archive to detect `<spine page-progression-direction="rtl">` without stack buffers.
pub noinline fn detectStreamEpubRtl(
    comptime ReaderMod: type,
    arch: *const ReaderMod.stream_zip.StreamZipArchive,
    src_hook: ReaderMod.stream_zip.ReadAtHook,
    comp_buf: []u8,
    work_buf: []u8,
) bool {
    if (work_buf.len < 2048) return false;
    const cont_cap = @min(work_buf.len / 4, 4096);
    const cont_buf = work_buf[0..cont_cap];
    const opf_buf = work_buf[cont_cap..];
    const cont_xml = arch.readEntryByName(src_hook, "META-INF/container.xml", comp_buf, cont_buf) catch return false;
    const opf_path = ReaderMod.zip_reader.extractContainerRootfile(cont_xml) orelse return false;
    const opf_xml = arch.readEntryByName(src_hook, opf_path, comp_buf, opf_buf) catch return false;
    const summary = ReaderMod.epub_adapter.parseOpfMetadata(opf_xml) catch return false;
    return summary.rtl_progression;
}

comptime {
    if (sdram_rbook_end > board.linker_scripts.sdram_rodata_base)
        @compileError("hw_rbook_opt SDRAM scratch overflows SDRAM_APP_ASSETS_CACHE");
    if (sdram_rbook_page_size < rbook.default_panel_gray4_bytes)
        @compileError("sdram_rbook_page_size must hold one 1072x1448 gray4 page");
}

fn sdramSlice(base: usize, size: usize) []u8 {
    if (builtin.os.tag == .freestanding) {
        const ptr: [*]u8 = @ptrFromInt(base);
        return ptr[0..size];
    }
    return &.{};
}

/// Blits a decoded packed `gray4` `.RBOOK` page (`src_w x src_h`) into `surf` inside `rect`
/// with aspect-preserving fit-contain (direct fast copy when dimensions match).
pub noinline fn blitGray4PageToSurface(
    src_gray4: []const u8,
    src_w: u16,
    src_h: u16,
    surf: *ui_gfx.Surface,
    rect: ui_gfx.Rect,
) bool {
    if (src_w == 0 or src_h == 0 or rect.w == 0 or rect.h == 0) return false;
    const src_stride: usize = (@as(usize, src_w) + 1) / 2;
    if (src_gray4.len < src_stride * @as(usize, src_h)) return false;

    const rw: u32 = rect.w;
    const rh: u32 = rect.h;
    const sw: u32 = src_w;
    const sh: u32 = src_h;
    var dst_w: u16 = undefined;
    var dst_h: u16 = undefined;
    if (sw * rh >= sh * rw) {
        dst_w = rect.w;
        dst_h = @intCast(@max(@as(u32, 1), @min(rh, (sh * rw) / sw)));
    } else {
        dst_h = rect.h;
        dst_w = @intCast(@max(@as(u32, 1), @min(rw, (sw * rh) / sh)));
    }
    if (dst_w < rect.w or dst_h < rect.h) surf.fillRect(rect, ui_gfx.Color.white);

    const ox: u16 = rect.x + (rect.w - dst_w) / 2;
    const oy: u16 = rect.y + (rect.h - dst_h) / 2;
    const step_x: u32 = (sw << 16) / @as(u32, dst_w);
    const step_y: u32 = (sh << 16) / @as(u32, dst_h);

    if (surf.format == .gray4 and surf.pixels != null) {
        const fb = surf.pixels.?;
        const gx0: usize = @as(usize, surf.clip.x) + ox;
        const gy0: usize = @as(usize, surf.clip.y) + oy;
        const max_w: usize = if (gx0 < surf.fb_w) @min(@as(usize, dst_w), surf.fb_w - gx0) else 0;
        const max_h: usize = if (gy0 < surf.fb_h) @min(@as(usize, dst_h), surf.fb_h - gy0) else 0;

        if (src_w == dst_w and src_h == dst_h and (gx0 & 1) == 0 and (max_w & 1) == 0) {
            const copy_bytes = max_w >> 1;
            const dst_x_byte = gx0 >> 1;
            for (0..max_h) |dy| {
                const dst_off = (gy0 + dy) * surf.stride_bytes + dst_x_byte;
                const src_off = dy * src_stride;
                @memcpy(fb[dst_off .. dst_off + copy_bytes], src_gray4[src_off .. src_off + copy_bytes]);
            }
            surf.markDirtyLocal(rect);
            return true;
        }

        var ay: u32 = 0;
        for (0..max_h) |dy| {
            const sy: usize = @min(@as(usize, ay >> 16), @as(usize, src_h) - 1);
            ay +%= step_y;
            const src_row = src_gray4[sy * src_stride ..];
            const dst_row = fb[(gy0 + dy) * surf.stride_bytes ..];
            var ax: u32 = 0;
            for (0..max_w) |dx| {
                const sx: usize = @min(@as(usize, ax >> 16), @as(usize, src_w) - 1);
                ax +%= step_x;
                const sb = src_row[sx >> 1];
                const g4: u8 = if ((sx & 1) == 0) (sb >> 4) else (sb & 0x0F);
                const gx = gx0 + dx;
                const bi = gx >> 1;
                dst_row[bi] = if ((gx & 1) == 0) (dst_row[bi] & 0x0F) | (g4 << 4) else (dst_row[bi] & 0xF0) | g4;
            }
        }
        surf.markDirtyLocal(rect);
        return true;
    }

    var ay: u32 = 0;
    for (0..dst_h) |dy_idx| {
        const dy: u16 = @intCast(dy_idx);
        const sy: usize = @min(@as(usize, ay >> 16), @as(usize, src_h) - 1);
        ay +%= step_y;
        const row_off = sy * src_stride;
        var ax: u32 = 0;
        for (0..dst_w) |dx_idx| {
            const dx: u16 = @intCast(dx_idx);
            const sx: usize = @min(@as(usize, ax >> 16), @as(usize, src_w) - 1);
            ax +%= step_x;
            const b = src_gray4[row_off + (sx >> 1)];
            const g4: u4 = if ((sx & 1) == 0) @truncate(b >> 4) else @truncate(b & 0x0F);
            surf.setPixelUncheckedDirty(ox + dx, oy + dy, ui_gfx.Color.fromGray4(g4));
        }
    }
    surf.markDirtyLocal(rect);
    return true;
}

/// Replaces the extension of `orig_name` (e.g. `"manga.cbz"`) with `".rbook"`.
pub fn buildRbookTargetName(orig_name: []const u8, out: []u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, orig_name, '.') orelse return null;
    if (dot == 0) return null;
    const stem = orig_name[0..dot];
    const ext = ".rbook";
    if (stem.len + ext.len > out.len) return null;
    @memcpy(out[0..stem.len], stem);
    @memcpy(out[stem.len .. stem.len + ext.len], ext);
    return out[0 .. stem.len + ext.len];
}

pub fn splitParentAndBase(abs_path: []const u8) ?struct { dir: []const u8, base: []const u8 } {
    if (abs_path.len < 2 or abs_path[0] != '/') return null;
    const slash = std.mem.lastIndexOfScalar(u8, abs_path, '/') orelse return null;
    const base = abs_path[slash + 1 ..];
    if (base.len == 0) return null;
    const dir = if (slash == 0) "/" else abs_path[0..slash];
    return .{ .dir = dir, .base = base };
}

fn naturalLess(a: []const u8, b: []const u8) bool {
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < a.len and ib < b.len) {
        const da = std.ascii.isDigit(a[ia]);
        const db = std.ascii.isDigit(b[ib]);
        if (da and db) {
            var va: u64 = 0;
            var vb: u64 = 0;
            while (ia < a.len and std.ascii.isDigit(a[ia])) : (ia += 1) {
                va = va *| 10 +| (a[ia] - '0');
            }
            while (ib < b.len and std.ascii.isDigit(b[ib])) : (ib += 1) {
                vb = vb *| 10 +| (b[ib] - '0');
            }
            if (va != vb) return va < vb;
        } else {
            const ca = std.ascii.toLower(a[ia]);
            const cb = std.ascii.toLower(b[ib]);
            if (ca != cb) return ca < cb;
            ia += 1;
            ib += 1;
        }
    }
    return a.len < b.len;
}

pub fn RbookAndStreamHost(
    comptime Sys: type,
    comptime FilesMod: type,
    comptime ReaderMod: type,
) type {
    const StreamZip = ReaderMod.stream_zip;
    const OptEntry = struct {
        entry: StreamZip.StreamZipEntry = .{},
    };
    const MetaArena = struct {
        zip_arch: StreamZip.StreamZipArchive = .{},
        opt_arch: StreamZip.StreamZipArchive = .{},
        opt_entries: [max_opt_pages]OptEntry = undefined,
    };

    comptime {
        if (@sizeOf(MetaArena) > sdram_rbook_meta_size)
            @compileError("RbookAndStreamHost MetaArena exceeds sdram_rbook_meta_size");
    }

    return struct {
        const Self = @This();
        const OptErr = FilesMod.OptimizeError;
        const OptReport = FilesMod.OptimizeReport;

        sys_ptr: ?*Sys = null,
        stream_path_buf: [max_opt_path_len]u8 = @splat(0),
        stream_path_len: u16 = 0,
        stream_size: u64 = 0,

        rbook_path_buf: [max_opt_path_len]u8 = @splat(0),
        rbook_path_len: u16 = 0,
        rbook_size: u64 = 0,
        rbook_reader: rbook.RbookReader = .{ .header = .{} },
        rbook_open: bool = false,
        rbook_generation: u32 = 1,
        page_cache: ReaderMod.cbz_pages.Gray4PageCache = .{},
        opt_dither: ReaderMod.cbz_decoder.DitherMode = .bayer4x4,
        opt_enhance: ReaderMod.cbz_decoder.ImageEnhanceSettings = .{},
        opt_fs_error_buf: [ReaderMod.cbz_decoder.fs_error_buf_len]i16 = @splat(0),

        pub fn setOptimizeDither(self: *Self, mode: ReaderMod.cbz_decoder.DitherMode) void {
            self.opt_dither = mode;
            self.opt_enhance.dither_mode = ReaderMod.cbz_decoder.enhanceDitherFromDecoder(mode);
        }

        pub fn setOptimizeEnhance(self: *Self, enhance: ReaderMod.cbz_decoder.ImageEnhanceSettings) void {
            var norm = enhance;
            norm.normalize();
            self.opt_enhance = norm;
            self.opt_dither = ReaderMod.cbz_decoder.ditherModeFromEnhance(norm.dither_mode);
        }

        pub fn invalidatePageCache(self: *Self) void {
            self.page_cache.invalidateAll();
            self.rbook_generation +%= 1;
            if (self.rbook_generation == 0) self.rbook_generation = 1;
        }

        pub fn pageCacheUsedKib(self: *const Self) u32 {
            return @intCast((self.page_cache.usedBytes() + 1023) / 1024);
        }

        fn metaArena() ?*MetaArena {
            if (builtin.os.tag == .freestanding) {
                return @ptrFromInt(sdram_rbook_meta_base);
            }
            return null;
        }

        pub fn attach(self: *Self, sys: *Sys) void {
            self.sys_ptr = sys;
            self.rbook_open = false;

            if (builtin.os.tag == .freestanding) {
                self.page_cache.attachBacking(
                    sdramSlice(sdram_page_cache_base, sdram_page_cache_size),
                    sdram_page_cache_slot_bytes,
                );
                sys.reader_app.cbz_pages.page_cache = &self.page_cache;
                sys.reader_app.pdf_pages.page_cache = &self.page_cache;
            }
            if (metaArena()) |arena| {
                sys.reader_app.attachStreamBookHook(.{
                    .ctx = @ptrCast(self),
                    .open_fn = openStreamZip,
                    .archive_storage = &arena.zip_arch,
                    .comp_scratch = sdramSlice(sdram_stream_zip_io_base, sdram_stream_zip_io_size),
                });
            }
            sys.reader_app.attachRbookHook(.{
                .ctx = @ptrCast(self),
                .open_fn = openRbookFile,
                .read_toc_fn = readRbookToc,
                .render_page_fn = renderRbookPage,
                .close_fn = closeRbookFile,
            });
            sys.files_app.inner.setOptimizeHook(.{
                .ctx = @ptrCast(self),
                .optimize_fn = optimizeFileToRbook,
            });
        }

        // --- 1. Streaming multi-GB ZIP host glue ---

        fn openStreamZip(raw: ?*anyopaque, path: []const u8) anyerror!StreamZip.ReadAtHook {
            const self: *Self = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            const sys = self.sys_ptr orelse return error.NotMounted;
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return error.NotMounted;
            if (path.len == 0 or path.len > self.stream_path_buf.len) return error.InvalidPath;
            sys.hw_services.rebindIoPtrs();
            const sz = try sys.hw_services.sd_svc.statFileSize(path);
            @memcpy(self.stream_path_buf[0..path.len], path);
            self.stream_path_len = @intCast(path.len);
            self.stream_size = sz;
            return .{
                .ctx = @ptrCast(self),
                .file_size = sz,
                .read_at = readStreamZipAt,
            };
        }

        fn readStreamZipAt(raw: ?*anyopaque, offset: u64, dst: []u8) usize {
            const self: *Self = @ptrCast(@alignCast(raw orelse return 0));
            const sys = self.sys_ptr orelse return 0;
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return 0;
            if (self.stream_path_len == 0) return 0;
            sys.hw_services.rebindIoPtrs();
            return sys.hw_services.sd_svc.readFileRange(
                self.stream_path_buf[0..self.stream_path_len],
                offset,
                dst,
            ) catch 0;
        }

        // --- 2. Native O(1) .RBOOK reader host glue ---

        fn rbookReadHook(self: *Self) rbook.ReadAtHook {
            return .{
                .ctx = @ptrCast(self),
                .file_size = self.rbook_size,
                .read_at_fn = readRbookAt,
            };
        }

        fn readRbookAt(raw: ?*anyopaque, offset: u64, dst: []u8) bool {
            const self: *Self = @ptrCast(@alignCast(raw orelse return false));
            const sys = self.sys_ptr orelse return false;
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return false;
            if (self.rbook_path_len == 0) return false;
            sys.hw_services.rebindIoPtrs();
            const got = sys.hw_services.sd_svc.readFileRange(
                self.rbook_path_buf[0..self.rbook_path_len],
                offset,
                dst,
            ) catch return false;
            return got == dst.len;
        }

        noinline fn openRbookFile(raw: ?*anyopaque, path: []const u8) anyerror!ReaderMod.RbookOpenInfo {
            const self: *Self = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            const sys = self.sys_ptr orelse return error.NotMounted;
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return error.NotMounted;
            if (path.len == 0 or path.len > self.rbook_path_buf.len) return error.InvalidPath;
            sys.hw_services.rebindIoPtrs();
            const sz = try sys.hw_services.sd_svc.statFileSize(path);
            @memcpy(self.rbook_path_buf[0..path.len], path);
            self.rbook_path_len = @intCast(path.len);
            self.rbook_size = sz;

            self.rbook_reader = try rbook.RbookReader.open(self.rbookReadHook());
            self.rbook_open = true;
            self.rbook_generation +%= 1;
            if (self.rbook_generation == 0) self.rbook_generation = 1;

            const h = &self.rbook_reader.header;
            var info = ReaderMod.RbookOpenInfo{
                .page_count = h.page_count,
                .panel_w = h.panel_w,
                .panel_h = h.panel_h,
                .is_rtl = h.isRtl(),
                .toc_count = h.toc_count,
            };
            if (h.title().len > 0) info.setTitle(h.title());
            if (h.author().len > 0) info.setAuthor(h.author());
            return info;
        }

        fn readRbookToc(raw: ?*anyopaque, idx: u32) ?ReaderMod.stream_book.RbookTocEntry {
            const self: *Self = @ptrCast(@alignCast(raw orelse return null));
            if (!self.rbook_open) return null;
            const rec = self.rbook_reader.readTocRecord(self.rbookReadHook(), idx) catch return null;
            const lbl = rec.label();
            var entry: ReaderMod.stream_book.RbookTocEntry = .{ .page_index = rec.page_index };
            const n = @min(lbl.len, entry.label_buf.len);
            @memcpy(entry.label_buf[0..n], lbl[0..n]);
            entry.label_len = @intCast(n);
            return entry;
        }

        noinline fn renderRbookPage(raw: ?*anyopaque, page_idx: u32, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) bool {
            const self: *Self = @ptrCast(@alignCast(raw orelse return false));
            if (!self.rbook_open) return false;
            const book_tag: u64 = 0x5242_4F4B ^ self.rbook_size ^ (@as(u64, self.rbook_path_len) << 32);
            if (self.page_cache.lookup(book_tag, page_idx, self.rbook_generation, rect.w, rect.h)) |cached_px| {
                if (ReaderMod.cbz_pages.Gray4PageCache.blitToSurface(cached_px, rect.w, rect.h, surf, rect)) {
                    return true;
                }
            }
            const page_buf = sdramSlice(sdram_rbook_page_base, sdram_rbook_page_size);
            const scratch = sdramSlice(sdram_rbook_scratch_base, sdram_rbook_scratch_size);
            if (page_buf.len < rbook.default_panel_gray4_bytes or scratch.len == 0) return false;

            const hook = self.rbookReadHook();
            const rec = self.rbook_reader.readPageRecord(hook, page_idx) catch return false;
            const inflate_fn = rbook.adaptInflate(ReaderMod.zip_reader.inflateRaw);
            const decoded_len = self.rbook_reader.loadPageRecordGray4(hook, rec, scratch, page_buf, inflate_fn) catch return false;
            const ok = blitGray4PageToSurface(page_buf[0..decoded_len], rec.width, rec.height, surf, rect);
            if (ok) {
                const needed = ui_gfx.Surface.bytesPerRow(rect.w, .gray4) * @as(usize, rect.h);
                if (self.page_cache.allocSlot(book_tag, page_idx, self.rbook_generation, rect.w, rect.h, needed)) |dst| {
                    _ = ReaderMod.cbz_pages.Gray4PageCache.captureFromSurface(surf, rect, dst);
                }
            }
            return ok;
        }

        fn closeRbookFile(raw: ?*anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return));
            self.rbook_open = false;
            self.invalidatePageCache();
        }

        // --- 3. On-Device .CBZ / Image .EPUB -> Verified .RBOOK Optimizer ---

        const PathReaderCtx = struct {
            sys: *Sys,
            path: []const u8,
            size: u64,

            fn streamZipHook(self: *PathReaderCtx) StreamZip.ReadAtHook {
                return .{ .ctx = @ptrCast(self), .file_size = self.size, .read_at = readZip };
            }

            fn rbookReadHook(self: *PathReaderCtx) rbook.ReadAtHook {
                return .{ .ctx = @ptrCast(self), .file_size = self.size, .read_at_fn = readRbook };
            }

            fn readZip(raw: ?*anyopaque, offset: u64, dst: []u8) usize {
                const c: *PathReaderCtx = @ptrCast(@alignCast(raw orelse return 0));
                c.sys.hw_services.rebindIoPtrs();
                return c.sys.hw_services.sd_svc.readFileRange(c.path, offset, dst) catch 0;
            }

            fn readRbook(raw: ?*anyopaque, offset: u64, dst: []u8) bool {
                const c: *PathReaderCtx = @ptrCast(@alignCast(raw orelse return false));
                c.sys.hw_services.rebindIoPtrs();
                const got = c.sys.hw_services.sd_svc.readFileRange(c.path, offset, dst) catch return false;
                return got == dst.len;
            }
        };

        const OptPageProvider = struct {
            src_hook: StreamZip.ReadAtHook,
            entries: []const OptEntry,
            io_buf: []u8,
            gray8_buf: []u8,
            decode_buf: []u8,
            dither: ReaderMod.cbz_decoder.DitherMode = .bayer4x4,
            enhance: ReaderMod.cbz_decoder.ImageEnhanceSettings = .{},
            fs_error_buf: ?[]i16 = null,

            fn hook(self: *OptPageProvider) rbook.PageProviderHook {
                return .{ .ctx = @ptrCast(self), .fetch_page_fn = fetchPage };
            }

            noinline fn fetchPage(raw: ?*anyopaque, page_idx: u32, raw_gray4: []u8) rbook.Error!rbook.PageMeta {
                const p: *OptPageProvider = @ptrCast(@alignCast(raw orelse return rbook.Error.InvalidPageIndex));
                if (page_idx >= p.entries.len) return rbook.Error.InvalidPageIndex;
                const ent = &p.entries[page_idx].entry;
                const img_bytes = StreamZip.readEntryData(p.src_hook, ent, p.decode_buf, p.io_buf) catch
                    return rbook.Error.IoError;
                _ = ReaderMod.cbz_decoder.decodeImageToGray4Buffer(
                    img_bytes,
                    raw_gray4,
                    rbook.default_panel_w,
                    rbook.default_panel_h,
                    p.gray8_buf,
                    p.decode_buf,
                    .{
                        .dither = p.dither,
                        .scale_mode = .fit_contain,
                        .fs_error_buf = p.fs_error_buf,
                        .enhance = p.enhance,
                    },
                ) catch return rbook.Error.IoError;
                return .{
                    .width = rbook.default_panel_w,
                    .height = rbook.default_panel_h,
                    .codec = .rle_gray4,
                };
            }
        };

        noinline fn collectSortedImageEntries(
            arena: *MetaArena,
            src_hook: StreamZip.ReadAtHook,
        ) OptErr!usize {
            StreamZip.StreamZipArchive.openInto(src_hook, &arena.opt_arch) catch return OptErr.NotSupported;
            const CollectCtx = struct {
                entries: []OptEntry,
                count: usize = 0,
                fn onEntry(raw: ?*anyopaque, entry: *const StreamZip.StreamZipEntry) bool {
                    const c: *@This() = @ptrCast(@alignCast(raw orelse return false));
                    if (c.count >= c.entries.len) return false;
                    const nm = entry.name();
                    if (nm.len == 0 or entry.isDirectory()) return true;
                    if (!ReaderMod.cbz_pages.isSupportedImageName(nm)) return true;
                    c.entries[c.count] = .{ .entry = entry.* };
                    c.count += 1;
                    return true;
                }
            };
            var cctx = CollectCtx{ .entries = &arena.opt_entries };
            _ = arena.opt_arch.iterateEntries(src_hook, &cctx, CollectCtx.onEntry) catch return OptErr.IoError;
            if (cctx.count == 0) return OptErr.NotSupported;

            // Insertion-sort naturally by archive path.
            var i: usize = 1;
            while (i < cctx.count) : (i += 1) {
                const key = arena.opt_entries[i];
                var j: usize = i;
                while (j > 0 and naturalLess(key.entry.name(), arena.opt_entries[j - 1].entry.name())) : (j -= 1) {
                    arena.opt_entries[j] = arena.opt_entries[j - 1];
                }
                arena.opt_entries[j] = key;
            }
            return cctx.count;
        }

        noinline fn optimizeFileToRbook(raw: ?*anyopaque, abs_path: []const u8) OptErr!OptReport {
            const self: *Self = @ptrCast(@alignCast(raw orelse return OptErr.BackendUnavailable));
            const sys = self.sys_ptr orelse return OptErr.BackendUnavailable;
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return OptErr.SdNotMounted;

            const arena = metaArena() orelse return OptErr.BackendUnavailable;
            const raw_page = sdramSlice(sdram_rbook_page_base, sdram_rbook_page_size);
            const enc_scratch = sdramSlice(sdram_rbook_scratch_base, sdram_rbook_scratch_size);
            const io_buf = sdramSlice(sdram_rbook_io_base, sdram_rbook_io_size);
            const gray8_buf = sdramSlice(app_hooks.sdram_cbz_gray8_base, app_hooks.sdram_cbz_gray8_size);
            const decode_buf = sdramSlice(app_hooks.sdram_cbz_decode_base, app_hooks.sdram_cbz_decode_size);
            if (raw_page.len < rbook.default_panel_gray4_bytes or enc_scratch.len < 65536 or io_buf.len == 0) {
                return OptErr.BackendUnavailable;
            }

            const parts = splitParentAndBase(abs_path) orelse return OptErr.IoError;
            const is_cbz = media.endsWithIgnoreCase(parts.base, ".CBZ");
            const is_epub = media.endsWithIgnoreCase(parts.base, ".EPUB");
            if (!is_cbz and !is_epub) return OptErr.NotSupported;

            var target_buf: [128]u8 = undefined;
            const target_name = buildRbookTargetName(parts.base, &target_buf) orelse return OptErr.IoError;

            sys.hw_services.rebindIoPtrs();
            const orig_size = sys.hw_services.sd_svc.statFileSize(abs_path) catch |err| return switch (err) {
                error.CardNotPresent, error.NotMounted, error.HotEjectLatched => OptErr.SdNotMounted,
                else => OptErr.IoError,
            };

            var src_ctx = PathReaderCtx{ .sys = sys, .path = abs_path, .size = orig_size };
            const page_count = try collectSortedImageEntries(arena, src_ctx.streamZipHook());
            const opf_rtl = if (is_epub)
                detectStreamEpubRtl(ReaderMod, &arena.opt_arch, src_ctx.streamZipHook(), io_buf, enc_scratch)
            else
                false;

            const dot = std.mem.lastIndexOfScalar(u8, parts.base, '.') orelse parts.base.len;
            const title_slice = parts.base[0..@min(dot, rbook.header_title_len)];

            sys.hw_services.rebindIoPtrs();
            var tw = sys.hw_services.sd_svc.openTempRandomWriter(parts.dir) catch |err| return switch (err) {
                error.DiskFull, error.DirectoryFull => OptErr.LowSpace,
                error.CardNotPresent, error.NotMounted, error.HotEjectLatched => OptErr.SdNotMounted,
                else => OptErr.IoError,
            };
            errdefer tw.abort();

            var provider = OptPageProvider{
                .src_hook = src_ctx.streamZipHook(),
                .entries = arena.opt_entries[0..page_count],
                .io_buf = io_buf,
                .gray8_buf = gray8_buf,
                .decode_buf = decode_buf,
                .dither = self.opt_dither,
                .enhance = self.opt_enhance,
                .fs_error_buf = &self.opt_fs_error_buf,
            };

            const write_rep = rbook.writeRbookFromPages(
                tw.rbookWriteHook(),
                .{
                    .flags = resolveRbookFlags(is_cbz, opf_rtl),
                    .panel_w = rbook.default_panel_w,
                    .panel_h = rbook.default_panel_h,
                    .title = title_slice,
                },
                @intCast(page_count),
                provider.hook(),
                &.{},
                raw_page,
                enc_scratch,
            ) catch {
                if (tw.last_err) |se| {
                    if (se == error.DiskFull) return OptErr.LowSpace;
                }
                return OptErr.IoError;
            };

            tw.syncDirEntry() catch return OptErr.IoError;

            // Full read-back CRC-32 verification of ~OPTxxxx.TMP before touching the original!
            var temp_path_buf: [max_opt_path_len]u8 = undefined;
            const temp_abs = media.joinDirAndFile(&temp_path_buf, parts.dir, tw.name()) orelse return OptErr.IoError;
            var verify_ctx = PathReaderCtx{ .sys = sys, .path = temp_abs, .size = write_rep.total_size };
            const inflate_fn = rbook.adaptInflate(ReaderMod.zip_reader.inflateRaw);
            _ = rbook.verifyRbook(verify_ctx.rbookReadHook(), enc_scratch, inflate_fn) catch {
                return OptErr.VerificationFailed;
            };

            // 100% verified: atomically promote ~OPTxxxx.TMP -> <base>.rbook and remove original.
            var temp_name_copy: [12]u8 = undefined;
            @memcpy(&temp_name_copy, tw.name());
            tw.disarm();
            sys.hw_services.rebindIoPtrs();
            sys.hw_services.sd_svc.commitTempSwap(parts.dir, &temp_name_copy, target_name, parts.base) catch {
                // Rename/swap failed: attempt orphan temp cleanup, keeping original 100% intact.
                _ = sys.hw_services.sd_svc.deleteFile(temp_abs) catch {};
                return OptErr.IoError;
            };

            // Refresh Reader's SD book shelf so the new .RBOOK is immediately openable.
            sys.hw_services.reloadBooksLibrary(&sys.reader_app);

            return .{
                .original_bytes = orig_size,
                .optimized_bytes = write_rep.total_size,
                .saved_bytes = @as(u64, orig_size) -| write_rep.total_size,
                .pages = write_rep.page_count,
            };
        }
    };
}

test "hw_rbook_opt target naming, path split, natural sort, and gray4 blit" {
    var nb: [32]u8 = undefined;
    try std.testing.expectEqualStrings("manga.rbook", buildRbookTargetName("manga.cbz", &nb).?);
    try std.testing.expectEqualStrings("Alice.rbook", buildRbookTargetName("Alice.EPUB", &nb).?);
    try std.testing.expectEqual(@as(?[]const u8, null), buildRbookTargetName("noext", &nb));

    const p1 = splitParentAndBase("/BOOKS/manga.cbz").?;
    try std.testing.expectEqualStrings("/BOOKS", p1.dir);
    try std.testing.expectEqualStrings("manga.cbz", p1.base);
    const p2 = splitParentAndBase("/root.cbz").?;
    try std.testing.expectEqualStrings("/", p2.dir);
    try std.testing.expectEqualStrings("root.cbz", p2.base);

    try std.testing.expect(naturalLess("page2.jpg", "page10.jpg"));
    try std.testing.expect(!naturalLess("page10.jpg", "page2.jpg"));

    var src_px: [2 * 4]u8 = @splat(0x00); // 4x4 all black
    var dst_fb: [8 * 8 / 2]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(8, 8, &dst_fb, .gray4);
    try std.testing.expect(blitGray4PageToSurface(&src_px, 4, 4, &surf, surf.bounds()));
    try std.testing.expectEqual(@as(u8, 0x00), dst_fb[0]);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}

test "hw_rbook_opt Python deflate_gray4 + FLAG_CRC_STORED + longstrip byte-for-byte roundtrip via zip_reader.inflateRaw" {
    const reader_mod = @import("apps/reader/root.zig");
    const expected_g4 = [_]u8{
        0x01, 0x22, 0x44, 0x66, 0x78, 0x9a, 0xbb, 0xdd, 0x01, 0x23, 0x45, 0x57, 0x79, 0x9a, 0xbc, 0xce,
        0x11, 0x33, 0x55, 0x67, 0x89, 0xaa, 0xcc, 0xee, 0x12, 0x34, 0x46, 0x68, 0x89, 0xab, 0xbd, 0xdf,
        0x22, 0x44, 0x66, 0x78, 0x9a, 0xbb, 0xdd, 0xef, 0x23, 0x35, 0x57, 0x78, 0x9a, 0xac, 0xce, 0xe0,
        0x33, 0x55, 0x67, 0x89, 0xaa, 0xcc, 0xde, 0xf1, 0x24, 0x46, 0x67, 0x89, 0x9b, 0xbd, 0xde, 0x01,
        0x44, 0x56, 0x78, 0x99, 0xbb, 0xcd, 0xef, 0x11, 0x35, 0x56, 0x78, 0x9a, 0xac, 0xcd, 0xe0, 0x12,
        0x45, 0x67, 0x88, 0xaa, 0xbc, 0xde, 0xf0, 0x22, 0x45, 0x67, 0x89, 0x9b, 0xbc, 0xde, 0x01, 0x13,
        0x56, 0x77, 0x99, 0xbb, 0xcd, 0xee, 0x11, 0x33, 0x56, 0x78, 0x9a, 0xac, 0xcd, 0xe0, 0x12, 0x24,
        0x66, 0x88, 0xaa, 0xbc, 0xdd, 0xf0, 0x22, 0x34, 0x67, 0x89, 0x9b, 0xbc, 0xde, 0xf1, 0x13, 0x34,
    };
    const rbook_blob = [_]u8{
        0x52, 0x42, 0x4f, 0x4b, 0x01, 0x00, 0x0b, 0x00, 0x01, 0x00, 0x00, 0x00, 0x10, 0x00, 0x10, 0x00,
        0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0xa0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x16, 0x4f, 0x6e, 0xff, 0x8f, 0xb4, 0x91, 0x59, 0x50, 0x79, 0x44, 0x65,
        0x66, 0x6c, 0x61, 0x74, 0x65, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x52, 0x41, 0x38, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0xa0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x70, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00,
        0x76, 0x27, 0x98, 0x5f, 0x10, 0x00, 0x10, 0x00, 0x02, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x63, 0x54, 0x72, 0x49, 0xab, 0x98, 0xb5, 0xfb, 0x2e, 0xa3, 0xb2, 0x6b, 0x78, 0xe5, 0xac, 0x3d,
        0xe7, 0x04, 0x8d, 0x43, 0xd3, 0x3b, 0x57, 0x9d, 0x79, 0x27, 0x64, 0xe2, 0x96, 0xd1, 0xb9, 0x7a,
        0xef, 0x7d, 0xa8, 0xf4, 0x7b, 0x65, 0xd3, 0xf0, 0x8a, 0x59, 0x6b, 0xce, 0x3d, 0x80, 0x48, 0xdf,
        0xfb, 0xa8, 0xe2, 0x96, 0xde, 0x39, 0x7b, 0xef, 0x3d, 0x46, 0x97, 0xb0, 0x8a, 0x99, 0xbb, 0xcf,
        0xbe, 0x17, 0x34, 0x0d, 0x03, 0x4a, 0x9f, 0x7d, 0x20, 0xe4, 0x9a, 0xde, 0xb1, 0x6a, 0xcf, 0xbd,
        0x0f, 0x4a, 0xae, 0x40, 0xe9, 0x3d, 0xf7, 0x18, 0x85, 0xc3, 0xca, 0x81, 0xd2, 0xef, 0x04, 0x8d,
        0xa1, 0xd2, 0x2a, 0x69, 0x40, 0xe9, 0xbb, 0x1f, 0x94, 0x4c, 0xc0, 0xd2, 0x1f, 0x85, 0x4d, 0x00,
    };
    const src = rbook.SliceSource{ .data = &rbook_blob };
    const rdr = try rbook.RbookReader.open(src.hook());
    try std.testing.expect(rdr.header.hasCrcStored());
    try std.testing.expect(rdr.header.isRtl());
    try std.testing.expectEqualStrings("PyDeflate", rdr.header.title());

    const rec = try rdr.readPageRecord(src.hook(), 0);
    try std.testing.expectEqual(rbook.PageCodec.deflate_gray4, rec.codec);
    try std.testing.expectEqual(rbook.PAGE_FLAG_LONGSTRIP_SLICE, rec.flags);

    const inflate_fn = rbook.adaptInflate(reader_mod.zip_reader.inflateRaw);
    var scratch: [512]u8 = undefined;
    var out_g4: [128]u8 = undefined;
    const n = try rdr.loadPageRecordGray4(src.hook(), rec, &scratch, &out_g4, inflate_fn);
    try std.testing.expectEqual(@as(usize, 128), n);
    try std.testing.expectEqualSlices(u8, &expected_g4, &out_g4);

    const vrep = try rbook.verifyRbook(src.hook(), &scratch, inflate_fn);
    try std.testing.expectEqual(@as(u32, 1), vrep.page_count);

    var fb: [128]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(16, 16, &fb, .gray4);
    try std.testing.expect(blitGray4PageToSurface(&out_g4, 16, 16, &surf, surf.bounds()));
    try std.testing.expectEqualSlices(u8, &expected_g4, &fb);
}

test "hw_rbook_opt propagates OPF RTL flag and supports 256B nested temp paths" {
    const reader_mod = @import("apps/reader/root.zig");
    const StreamZip = reader_mod.stream_zip;

    try std.testing.expectEqual(rbook.FLAG_IMAGE_PAGES | rbook.FLAG_CRC_STORED | rbook.FLAG_RTL, resolveRbookFlags(true, false));
    try std.testing.expectEqual(rbook.FLAG_IMAGE_PAGES | rbook.FLAG_CRC_STORED | rbook.FLAG_RTL, resolveRbookFlags(false, true));
    try std.testing.expectEqual(rbook.FLAG_IMAGE_PAGES | rbook.FLAG_CRC_STORED, resolveRbookFlags(false, false));

    const ZipBuilder = struct {
        fn buildStoredZip(out: []u8, entries: []const struct { name: []const u8, body: []const u8 }) usize {
            var pos: usize = 0;
            var offsets: [4]u32 = @splat(0);
            for (entries, 0..) |e, idx| {
                offsets[idx] = @intCast(pos);
                const crc = std.hash.Crc32.hash(e.body);
                std.mem.writeInt(u32, out[pos..][0..4], 0x0403_4b50, .little);
                std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
                std.mem.writeInt(u16, out[pos + 6 ..][0..2], 0, .little);
                std.mem.writeInt(u16, out[pos + 8 ..][0..2], 0, .little);
                std.mem.writeInt(u16, out[pos + 10 ..][0..2], 0, .little);
                std.mem.writeInt(u16, out[pos + 12 ..][0..2], 0, .little);
                std.mem.writeInt(u32, out[pos + 14 ..][0..4], crc, .little);
                std.mem.writeInt(u32, out[pos + 18 ..][0..4], @intCast(e.body.len), .little);
                std.mem.writeInt(u32, out[pos + 22 ..][0..4], @intCast(e.body.len), .little);
                std.mem.writeInt(u16, out[pos + 26 ..][0..2], @intCast(e.name.len), .little);
                std.mem.writeInt(u16, out[pos + 28 ..][0..2], 0, .little);
                pos += 30;
                @memcpy(out[pos .. pos + e.name.len], e.name);
                pos += e.name.len;
                @memcpy(out[pos .. pos + e.body.len], e.body);
                pos += e.body.len;
            }
            const cd_start: u32 = @intCast(pos);
            for (entries, 0..) |e, idx| {
                const crc = std.hash.Crc32.hash(e.body);
                std.mem.writeInt(u32, out[pos..][0..4], 0x0201_4b50, .little);
                std.mem.writeInt(u16, out[pos + 4 ..][0..2], 20, .little);
                std.mem.writeInt(u16, out[pos + 6 ..][0..2], 20, .little);
                std.mem.writeInt(u16, out[pos + 8 ..][0..2], 0, .little);
                std.mem.writeInt(u16, out[pos + 10 ..][0..2], 0, .little);
                std.mem.writeInt(u16, out[pos + 12 ..][0..2], 0, .little);
                std.mem.writeInt(u16, out[pos + 14 ..][0..2], 0, .little);
                std.mem.writeInt(u32, out[pos + 16 ..][0..4], crc, .little);
                std.mem.writeInt(u32, out[pos + 20 ..][0..4], @intCast(e.body.len), .little);
                std.mem.writeInt(u32, out[pos + 24 ..][0..4], @intCast(e.body.len), .little);
                std.mem.writeInt(u16, out[pos + 28 ..][0..2], @intCast(e.name.len), .little);
                std.mem.writeInt(u16, out[pos + 30 ..][0..2], 0, .little);
                std.mem.writeInt(u16, out[pos + 32 ..][0..2], 0, .little);
                std.mem.writeInt(u16, out[pos + 34 ..][0..2], 0, .little);
                std.mem.writeInt(u16, out[pos + 36 ..][0..2], 0, .little);
                std.mem.writeInt(u32, out[pos + 38 ..][0..4], 0, .little);
                std.mem.writeInt(u32, out[pos + 42 ..][0..4], offsets[idx], .little);
                pos += 46;
                @memcpy(out[pos .. pos + e.name.len], e.name);
                pos += e.name.len;
            }
            const cd_size: u32 = @intCast(pos - cd_start);
            std.mem.writeInt(u32, out[pos..][0..4], 0x0605_4b50, .little);
            std.mem.writeInt(u16, out[pos + 4 ..][0..2], 0, .little);
            std.mem.writeInt(u16, out[pos + 6 ..][0..2], 0, .little);
            std.mem.writeInt(u16, out[pos + 8 ..][0..2], @intCast(entries.len), .little);
            std.mem.writeInt(u16, out[pos + 10 ..][0..2], @intCast(entries.len), .little);
            std.mem.writeInt(u32, out[pos + 12 ..][0..4], cd_size, .little);
            std.mem.writeInt(u32, out[pos + 16 ..][0..4], cd_start, .little);
            std.mem.writeInt(u16, out[pos + 20 ..][0..2], 0, .little);
            return pos + 22;
        }
    };

    const container_xml =
        \\<?xml version="1.0"?>
        \\<container version="1.0"><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>
    ;
    const rtl_opf =
        \\<package><metadata><dc:title>Manga</dc:title></metadata>
        \\<manifest><item id="p1" href="p1.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine page-progression-direction="rtl"><itemref idref="p1"/></spine></package>
    ;
    const ltr_opf =
        \\<package><metadata><dc:title>Novel</dc:title></metadata>
        \\<manifest><item id="p1" href="p1.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine page-progression-direction="ltr"><itemref idref="p1"/></spine></package>
    ;

    var zip_buf: [2048]u8 = @splat(0);
    var comp_buf: [2048]u8 = undefined;
    var work_buf: [8192]u8 = undefined;

    const rtl_len = ZipBuilder.buildStoredZip(&zip_buf, &.{
        .{ .name = "META-INF/container.xml", .body = container_xml },
        .{ .name = "OEBPS/content.opf", .body = rtl_opf },
    });
    var rtl_src = StreamZip.SliceSource.init(zip_buf[0..rtl_len]);
    var arch: StreamZip.StreamZipArchive = .{};
    try StreamZip.StreamZipArchive.openInto(rtl_src.hook(), &arch);
    const rtl_flag = detectStreamEpubRtl(reader_mod, &arch, rtl_src.hook(), &comp_buf, &work_buf);
    try std.testing.expect(rtl_flag);
    try std.testing.expectEqual(rbook.FLAG_IMAGE_PAGES | rbook.FLAG_CRC_STORED | rbook.FLAG_RTL, resolveRbookFlags(false, rtl_flag));

    const ltr_len = ZipBuilder.buildStoredZip(&zip_buf, &.{
        .{ .name = "META-INF/container.xml", .body = container_xml },
        .{ .name = "OEBPS/content.opf", .body = ltr_opf },
    });
    var ltr_src = StreamZip.SliceSource.init(zip_buf[0..ltr_len]);
    try StreamZip.StreamZipArchive.openInto(ltr_src.hook(), &arch);
    const ltr_flag = detectStreamEpubRtl(reader_mod, &arch, ltr_src.hook(), &comp_buf, &work_buf);
    try std.testing.expect(!ltr_flag);
    try std.testing.expectEqual(rbook.FLAG_IMAGE_PAGES | rbook.FLAG_CRC_STORED, resolveRbookFlags(false, ltr_flag));

    // Verify 256B temp path buffer accepts deeply nested directories > 114B.
    const deep_dir = "/BOOKS/JAPANESE_MANGA/COLLECTION_2026/PUBLISHER_ARCHIVE/SERIES_VOLUME_01/SUBFOLDER_ALPHA/CHAPTERS_HIGHRES/EDITION_DELUXE";
    try std.testing.expect(deep_dir.len > 114);
    var temp_path_buf: [max_opt_path_len]u8 = undefined;
    const joined = media.joinDirAndFile(&temp_path_buf, deep_dir, "~OPT0001.TMP") orelse return error.TestUnexpectedResult;
    try std.testing.expect(joined.len > 128);
    try std.testing.expect(std.mem.endsWith(u8, joined, "/~OPT0001.TMP"));
}

test "hw_rbook_opt SDRAM layout separates stream_zip_io from rbook_io and reclaims 6 MiB page cache" {
    try std.testing.expect(sdram_stream_zip_io_base >= sdram_rbook_io_base + sdram_rbook_io_size);
    try std.testing.expect(sdram_page_cache_base >= sdram_rbook_meta_base + sdram_rbook_meta_size);
    try std.testing.expectEqual(@as(usize, 6), sdram_page_cache_slots);
    try std.testing.expectEqual(@as(usize, 6 * 768 * 1024), sdram_page_cache_size);
    try std.testing.expect(sdram_rbook_end <= assets_cache.base + assets_cache.size);
    try std.testing.expectEqual(@as(usize, 1024), max_opt_pages);
}
