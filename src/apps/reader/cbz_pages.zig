//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap CBZ / manga page renderer binding for the E-Reader reading view.
//! Streams the active spread through a host `CbzPageLoaderHook` (SD) or the
//! resident `BookLoaderHook` archive, then decodes and dithers it into the
//! page rect via `cbz_decoder.loadAndCompositeSpread`.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const cbz_mod = @import("cbz_adapter.zig");
const decoder = @import("cbz_decoder.zig");
const zip_mod = @import("zip_reader.zig");
const reader_mod = @import("reader.zig");
const comic_info_mod = @import("comic_info.zig");
const longstrip_mod = @import("longstrip.zig");
const zoom_blit_mod = @import("zoom_blit.zig");
const image_enhance = @import("image_enhance.zig");
const loupe_mod = @import("loupe.zig");

pub const CbzPageLoaderHook = decoder.CbzPageLoaderHook;
pub const DecodeError = decoder.DecodeError;
pub const ImageEnhanceSettings = image_enhance.ImageEnhanceSettings;
pub const ImageDitherMode = image_enhance.ImageDitherMode;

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
    dither: decoder.DitherMode = .floyd_steinberg,
    fs_error_buf: ?[]i16 = null,
    enhance: image_enhance.ImageEnhanceSettings = .{},
};

/// Zero-heap, fixed-slot decoded `gray4` SDRAM page cache shared by CBZ, PDF/DjVu, and `.RBOOK`.
/// Reclaims the unallocated SDRAM tail (`8 x 768 KiB = 6.0 MiB`) for `< 3 ms` N+1 / N-1 turns
/// and instant HUD-toggle repaints, with `generation` invalidation and LRU eviction.
pub const Gray4PageCache = struct {
    pub const max_slots: usize = 8;
    pub const default_slot_bytes: usize = 768 * 1024;

    pub const SlotMeta = struct {
        valid: bool = false,
        book_tag: u64 = 0,
        page_index: u32 = 0,
        generation: u32 = 0,
        width: u16 = 0,
        height: u16 = 0,
        byte_len: u32 = 0,
        lru_seq: u32 = 0,
    };

    backing: []u8 = &.{},
    slot_stride: usize = 0,
    slot_count: usize = 0,
    slots: [max_slots]SlotMeta = @splat(.{}),
    lru_clock: u32 = 1,
    hits: u32 = 0,
    misses: u32 = 0,
    evictions: u32 = 0,

    pub fn attachBacking(self: *Gray4PageCache, backing: []u8, slot_stride: usize) void {
        self.invalidateAll();
        if (slot_stride == 0 or backing.len < slot_stride) {
            self.backing = &.{};
            self.slot_stride = 0;
            self.slot_count = 0;
            return;
        }
        self.backing = backing;
        self.slot_stride = slot_stride;
        self.slot_count = @min(max_slots, backing.len / slot_stride);
    }

    pub fn isAttached(self: *const Gray4PageCache) bool {
        return self.slot_count > 0 and self.slot_stride > 0 and self.backing.len >= self.slot_stride;
    }

    pub fn invalidateAll(self: *Gray4PageCache) void {
        for (&self.slots) |*sl| sl.valid = false;
    }

    pub fn invalidateBook(self: *Gray4PageCache, book_tag: u64) void {
        for (&self.slots) |*sl| {
            if (sl.valid and sl.book_tag == book_tag) sl.valid = false;
        }
    }

    pub fn usedSlots(self: *const Gray4PageCache) usize {
        var n: usize = 0;
        for (self.slots[0..self.slot_count]) |sl| {
            if (sl.valid) n += 1;
        }
        return n;
    }

    pub fn usedBytes(self: *const Gray4PageCache) usize {
        var total: usize = 0;
        for (self.slots[0..self.slot_count]) |sl| {
            if (sl.valid) total += sl.byte_len;
        }
        return total;
    }

    fn slotSlice(self: *Gray4PageCache, idx: usize) []u8 {
        const off = idx * self.slot_stride;
        return self.backing[off .. off + self.slot_stride];
    }

    fn slotSliceConst(self: *const Gray4PageCache, idx: usize) []const u8 {
        const off = idx * self.slot_stride;
        return self.backing[off .. off + self.slot_stride];
    }

    pub noinline fn lookup(
        self: *Gray4PageCache,
        book_tag: u64,
        page_index: u32,
        generation: u32,
        width: u16,
        height: u16,
    ) ?[]const u8 {
        if (!self.isAttached()) return null;
        for (self.slots[0..self.slot_count], 0..) |*sl, idx| {
            if (sl.valid and sl.book_tag == book_tag and sl.page_index == page_index and
                sl.generation == generation and sl.width == width and sl.height == height)
            {
                self.lru_clock +%= 1;
                sl.lru_seq = self.lru_clock;
                self.hits +|= 1;
                return self.slotSliceConst(idx)[0..sl.byte_len];
            }
        }
        self.misses +|= 1;
        return null;
    }

    pub noinline fn allocSlot(
        self: *Gray4PageCache,
        book_tag: u64,
        page_index: u32,
        generation: u32,
        width: u16,
        height: u16,
        byte_len: usize,
    ) ?[]u8 {
        if (!self.isAttached() or byte_len == 0 or byte_len > self.slot_stride) return null;
        var chosen: usize = 0;
        var found_free = false;
        var oldest_seq: u32 = std.math.maxInt(u32);
        for (self.slots[0..self.slot_count], 0..) |sl, idx| {
            if (!sl.valid or (sl.book_tag == book_tag and sl.page_index == page_index and sl.generation == generation)) {
                chosen = idx;
                found_free = true;
                break;
            }
            if (sl.lru_seq < oldest_seq) {
                oldest_seq = sl.lru_seq;
                chosen = idx;
            }
        }
        if (!found_free and self.slots[chosen].valid) {
            self.evictions +|= 1;
        }
        self.lru_clock +%= 1;
        self.slots[chosen] = .{
            .valid = true,
            .book_tag = book_tag,
            .page_index = page_index,
            .generation = generation,
            .width = width,
            .height = height,
            .byte_len = @intCast(byte_len),
            .lru_seq = self.lru_clock,
        };
        return self.slotSlice(chosen)[0..byte_len];
    }

    noinline fn copyGray4Rect(src: []const u8, src_stride: usize, sx0: usize, sy0: usize, dst: []u8, dst_stride: usize, dx0: usize, dy0: usize, w: usize, h: usize) void {
        if ((sx0 & 1) == 0 and (dx0 & 1) == 0 and (w & 1) == 0) {
            const cb = w >> 1;
            for (0..h) |ry| {
                @memcpy(dst[(dy0 + ry) * dst_stride + (dx0 >> 1) ..][0..cb], src[(sy0 + ry) * src_stride + (sx0 >> 1) ..][0..cb]);
            }
            return;
        }
        for (0..h) |ry| {
            const srow = src[(sy0 + ry) * src_stride ..];
            const drow = dst[(dy0 + ry) * dst_stride ..];
            for (0..w) |rx| {
                const sx = sx0 + rx;
                const sb = srow[sx >> 1];
                const g4: u8 = if ((sx & 1) == 0) (sb >> 4) else (sb & 0x0F);
                const dx = dx0 + rx;
                const bi = dx >> 1;
                drow[bi] = if ((dx & 1) == 0) (drow[bi] & 0x0F) | (g4 << 4) else (drow[bi] & 0xF0) | g4;
            }
        }
    }

    /// Fast 2-pixel-per-byte blit from cached packed `gray4` buffer into `surf` at `rect`.
    pub noinline fn blitToSurface(src: []const u8, w: u16, h: u16, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) bool {
        if (w == 0 or h == 0 or rect.w != w or rect.h != h) return false;
        const src_stride = ui_gfx.Surface.bytesPerRow(w, .gray4);
        if (src.len < src_stride * @as(usize, h)) return false;
        if (surf.format == .gray4 and surf.pixels != null) {
            const gx0: usize = @as(usize, surf.clip.x) + rect.x;
            const gy0: usize = @as(usize, surf.clip.y) + rect.y;
            const max_w: usize = if (gx0 < surf.fb_w) @min(@as(usize, w), surf.fb_w - gx0) else 0;
            const max_h: usize = if (gy0 < surf.fb_h) @min(@as(usize, h), surf.fb_h - gy0) else 0;
            copyGray4Rect(src, src_stride, 0, 0, surf.pixels.?, surf.stride_bytes, gx0, gy0, max_w, max_h);
            surf.markDirtyLocal(rect);
            return true;
        }
        if (builtin.os.tag == .freestanding) return false;
        for (0..h) |dy| {
            const src_row = src[dy * src_stride ..];
            for (0..w) |dx| {
                const sb = src_row[dx >> 1];
                const g4: u4 = if ((dx & 1) == 0) @truncate(sb >> 4) else @truncate(sb & 0x0F);
                surf.setPixel(rect.x + @as(u16, @intCast(dx)), rect.y + @as(u16, @intCast(dy)), ui_gfx.Color.fromGray4(g4));
            }
        }
        return true;
    }

    /// Snapshot rendered packed `gray4` pixels from `surf` at `rect` into `dst`.
    pub noinline fn captureFromSurface(surf: *const ui_gfx.Surface, rect: ui_gfx.Rect, dst: []u8) bool {
        if (rect.w == 0 or rect.h == 0 or surf.format != .gray4 or surf.pixels == null) return false;
        const dst_stride = ui_gfx.Surface.bytesPerRow(rect.w, .gray4);
        const total = dst_stride * @as(usize, rect.h);
        if (dst.len < total) return false;
        const gx0: usize = @as(usize, surf.clip.x) + rect.x;
        const gy0: usize = @as(usize, surf.clip.y) + rect.y;
        if (gx0 + rect.w > surf.fb_w or gy0 + rect.h > surf.fb_h) return false;
        if (((gx0 | rect.w) & 1) != 0) @memset(dst[0..total], 0);
        copyGray4Rect(surf.pixels.?, surf.stride_bytes, gx0, gy0, dst, dst_stride, 0, 0, rect.w, rect.h);
        return true;
    }
};

pub const RenderErrorInfo = struct {
    err: DecodeError,
    format: decoder.ImageFormat = .unknown,
    width: u32 = 0,
    height: u32 = 0,
    page_index: usize = 0,
};

pub fn describeDecodeError(err: DecodeError) []const u8 {
    return switch (err) {
        error.UnsupportedFormat => "Unsupported format",
        error.UnsupportedProgressive => "Unsupported progressive JPEG",
        error.UnsupportedArithmetic => "Unsupported arithmetic JPEG",
        error.UnsupportedColorSpace => "Unsupported color space",
        error.UnsupportedInterlaced => "Unsupported interlaced image",
        error.UnsupportedBitDepth => "Unsupported bit depth",
        error.InvalidJpeg => "Corrupt JPEG",
        error.InvalidPng => "Corrupt PNG",
        error.InvalidPgm => "Corrupt PGM",
        error.InvalidWebp => "Corrupt WebP",
        error.InvalidDeflate => "Corrupt deflate stream",
        error.TruncatedInput => "Truncated image",
        error.BufferTooSmall => "Decode buffer too small",
        error.InvalidDimensions => "Dimensions out of range",
        error.InvalidCropRect => "Invalid crop rect",
        error.IoFailed => "Archive read failed",
    };
}

pub fn formatName(fmt: decoder.ImageFormat) []const u8 {
    return ([5][]const u8{ "", "JPEG", "PNG", "PGM", "WebP" })[@backingInt(fmt)];
}

pub const CbzPageRenderer = struct {
    loader: ?CbzPageLoaderHook = null,
    resident_archive: []const u8 = &.{},
    bufs: ?CbzRenderBuffers = null,
    page_cache: ?*Gray4PageCache = null,
    page_generation: u32 = 1,
    cache_book_tag: u64 = 0x4342_5A30,
    last_error: ?DecodeError = null,
    last_error_info: ?RenderErrorInfo = null,
    pages_drawn: u32 = 0,
    enhance: image_enhance.ImageEnhanceSettings = .{},
    dither_override: ?decoder.DitherMode = null,
    fs_error_buf: [image_enhance.fs_error_buf_len]i16 = @splat(0),

    pub fn setEnhance(self: *CbzPageRenderer, settings: image_enhance.ImageEnhanceSettings) void {
        var norm = settings;
        norm.normalize();
        self.enhance = norm;
        self.dither_override = decoder.ditherModeFromEnhance(norm.dither_mode);
        self.bumpGeneration();
    }

    pub fn setDitherMode(self: *CbzPageRenderer, mode: decoder.DitherMode) void {
        self.dither_override = mode;
        self.enhance.dither_mode = decoder.enhanceDitherFromDecoder(mode);
        self.bumpGeneration();
    }

    pub fn effectiveDither(self: *const CbzPageRenderer) decoder.DitherMode {
        if (self.dither_override) |m| return m;
        if (self.bufs) |b| return b.dither;
        return decoder.ditherModeFromEnhance(self.enhance.dither_mode);
    }

    fn effectiveFsBuf(self: *CbzPageRenderer, bufs: CbzRenderBuffers) []i16 {
        return bufs.fs_error_buf orelse &self.fs_error_buf;
    }

    pub fn formatErrorMessage(self: *const CbzPageRenderer, out: []u8) []const u8 {
        const err = self.last_error orelse {
            if (self.bufs == null) return "Image decode buffer unavailable";
            if (self.loader == null and self.resident_archive.len == 0) return "Archive reader unavailable";
            return "Unable to render image page";
        };
        const base = describeDecodeError(err);
        if (self.last_error_info) |info| {
            const fnm = formatName(info.format);
            const has_dim = info.width > 0 and info.height > 0;
            if (has_dim or fnm.len > 0) {
                var w = ui_gfx.fmt.SliceWriter.init(out);
                w.writeSlice(base);
                w.writeSlice(" (");
                if (has_dim) {
                    w.writeUint(info.width);
                    w.writeByte('x');
                    w.writeUint(info.height);
                    if (fnm.len > 0) w.writeByte(' ');
                }
                if (fnm.len > 0) w.writeSlice(fnm);
                w.writeByte(')');
                return w.written();
            }
        }
        return base;
    }

    noinline fn failErr(self: *CbzPageRenderer, err: DecodeError, w: u32, h: u32, page_index: usize) bool {
        self.last_error = err;
        self.last_error_info = .{ .err = err, .width = w, .height = h, .page_index = page_index };
        return false;
    }

    pub fn bumpGeneration(self: *CbzPageRenderer) void {
        self.page_generation +%= 1;
        if (self.page_generation == 0) self.page_generation = 1;
    }

    /// Explicit host loader if attached, else a loader over `resident_archive`.
    pub noinline fn effectiveLoader(self: *CbzPageRenderer) ?CbzPageLoaderHook {
        if (self.loader) |l| return l;
        if (self.resident_archive.len == 0) return null;
        return .{ .ctx = self, .read_entry = readResident };
    }

    noinline fn cbzBookTag(self: *const CbzPageRenderer, cbz: *const cbz_mod.CbzAdapter, zoom: reader_mod.ZoomState) u64 {
        const tag_rtl: u64 = if (cbz.rtl) 1 else 0;
        const tag_mode: u64 = @as(u64, @backingInt(cbz.spread_mode)) << 1;
        const tag_wide: u64 = @as(u64, @backingInt(cbz.wide_spread_mode)) << 3;
        const tag_cov: u64 = if (cbz.cover_single) @as(u64, 1) << 5 else 0;
        const tag_cnt: u64 = @as(u64, @intCast(cbz.page_count)) << 8;
        const p0_off: u64 = if (cbz.page_count > 0) cbz.pages[0].archive_offset else 0;
        const tag_dith: u64 = @as(u64, @backingInt(self.effectiveDither())) << 6;
        const tag_gut: u64 = @as(u64, cbz.gutter_crop_pct) << 18;
        return self.cache_book_tag ^ tag_rtl ^ tag_mode ^ tag_wide ^ tag_cov ^ tag_dith ^ tag_cnt ^ tag_gut ^
            (p0_off << 24) ^ zoom_blit_mod.zoomCacheTag(zoom) ^ self.enhance.cacheHash();
    }

    noinline fn drawSpreadSlot(self: *CbzPageRenderer, cbz: *const cbz_mod.CbzAdapter, slot: cbz_mod.SpreadSlot, hook: CbzPageLoaderHook, bufs: CbzRenderBuffers, zoom: reader_mod.ZoomState, rot90: bool, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) DecodeError!void {
        const p0 = &cbz.pages[slot.primary_page];
        const secondary: ?decoder.SpreadPageRef = if (slot.secondary_page) |si|
            .{ .entry_offset = cbz.pages[si].archive_offset, .compressed_size = cbz.pages[si].compressed_size }
        else
            null;
        const eff_enhance = if (!self.enhance.isIdentity()) self.enhance else bufs.enhance;
        return decoder.loadAndCompositeSpread(
            hook,
            .{ .entry_offset = p0.archive_offset, .compressed_size = p0.compressed_size, .half_crop = mapHalfCrop(slot.half_split) },
            secondary,
            surf,
            rect,
            bufs.io_scratch,
            bufs.gray8_scratch,
            bufs.decode_scratch,
            .{
                .rtl = cbz.rtl,
                .gutter_crop_pct = if (slot.gutter_crop_pct > 0) slot.gutter_crop_pct else eff_enhance.gutter_crop_pct,
                .dither = self.effectiveDither(),
                .zoom = .{ .scale_pct = zoom.scale_pct, .pan_x = zoom.pan_x, .pan_y = zoom.pan_y },
                .rotate_90 = rot90,
                .fs_error_buf = self.effectiveFsBuf(bufs),
                .enhance = eff_enhance,
            },
        );
    }

    fn mapHalfCrop(hc: cbz_mod.HalfSplit) decoder.HalfCrop {
        return switch (hc) {
            .none => .none,
            .left_half => .left_half,
            .right_half => .right_half,
        };
    }

    /// Decodes spread `spread_idx` of `cbz` at 100% zoom into `rect` on `surf`.
    pub fn renderSpread(self: *CbzPageRenderer, cbz: *const cbz_mod.CbzAdapter, spread_idx: usize, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) bool {
        return self.renderSpreadWithViewport(cbz, spread_idx, .{}, surf, rect);
    }

    /// Decodes spread `spread_idx` of `cbz` with real zoom, pan, half-split, and wide-rotate support.
    pub noinline fn renderSpreadWithViewport(
        self: *CbzPageRenderer,
        cbz: *const cbz_mod.CbzAdapter,
        spread_idx: usize,
        zoom: reader_mod.ZoomState,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        const bufs = self.bufs orelse return self.failErr(error.BufferTooSmall, 0, 0, spread_idx);
        const hook = self.effectiveLoader() orelse return self.failErr(error.IoFailed, 0, 0, spread_idx);
        const slot = cbz.spreadAt(spread_idx) orelse return false;
        const book_tag = self.cbzBookTag(cbz, zoom);
        const page_u32: u32 = @intCast(spread_idx);

        if (self.page_cache) |cache| {
            if (cache.lookup(book_tag, page_u32, self.page_generation, rect.w, rect.h)) |cached_px| {
                if (Gray4PageCache.blitToSurface(cached_px, rect.w, rect.h, surf, rect)) {
                    self.last_error = null;
                    self.pages_drawn +|= 1;
                    return true;
                }
            }
        }

        const p0 = &cbz.pages[slot.primary_page];
        const rot90 = (cbz.wide_spread_mode == .rotate_90) and slot.is_landscape_solo and slot.secondary_page == null;
        self.drawSpreadSlot(cbz, slot, hook, bufs, zoom, rot90, surf, rect) catch |err| {
            return self.failErr(err, p0.width_px, p0.fullHeightPx(), slot.primary_page);
        };

        if (self.page_cache) |cache| {
            const needed = ui_gfx.Surface.bytesPerRow(rect.w, .gray4) * @as(usize, rect.h);
            if (cache.allocSlot(book_tag, page_u32, self.page_generation, rect.w, rect.h, needed)) |dst| {
                _ = Gray4PageCache.captureFromSurface(surf, rect, dst);
            }
        }

        self.last_error = null;
        self.last_error_info = null;
        self.pages_drawn +|= 1;
        return true;
    }

    /// Renders a seamless vertical long-strip viewport starting at `global_y`.
    pub noinline fn renderLongstrip(
        self: *CbzPageRenderer,
        cbz: *cbz_mod.CbzAdapter,
        global_y: u64,
        zoom: reader_mod.ZoomState,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        const bufs = self.bufs orelse return self.failErr(error.BufferTooSmall, 0, 0, 0);
        const hook = self.effectiveLoader() orelse return self.failErr(error.IoFailed, 0, 0, 0);
        var err_out: ?DecodeError = null;
        const eff_enhance = if (!self.enhance.isIdentity()) self.enhance else bufs.enhance;
        const ok = longstrip_mod.compositeLongstripViewportEnhanced(
            cbz,
            hook,
            global_y,
            zoom,
            surf,
            rect,
            bufs.io_scratch,
            bufs.gray8_scratch,
            bufs.decode_scratch,
            self.effectiveDither(),
            eff_enhance,
            self.effectiveFsBuf(bufs),
            &err_out,
        );
        if (ok) {
            self.last_error = null;
            self.last_error_info = null;
            self.pages_drawn +|= 1;
        } else if (err_out) |e| {
            _ = self.failErr(e, 0, 0, 0);
        }
        return ok;
    }

    /// Speculatively decode spread `spread_idx` (e.g. N+1 or N-1) directly into the SDRAM page cache.
    pub noinline fn prefetchSpread(self: *CbzPageRenderer, cbz: *const cbz_mod.CbzAdapter, spread_idx: usize, width: u16, height: u16) bool {
        const cache = self.page_cache orelse return false;
        if (!cache.isAttached() or width == 0 or height == 0) return false;
        const bufs = self.bufs orelse return false;
        const hook = self.effectiveLoader() orelse return false;
        const slot = cbz.spreadAt(spread_idx) orelse return false;
        const book_tag = self.cbzBookTag(cbz, .{});
        const page_u32: u32 = @intCast(spread_idx);
        if (cache.lookup(book_tag, page_u32, self.page_generation, width, height) != null) return true;
        const needed = ui_gfx.Surface.bytesPerRow(width, .gray4) * @as(usize, height);
        const dst = cache.allocSlot(book_tag, page_u32, self.page_generation, width, height, needed) orelse return false;
        @memset(dst, 0xFF);
        var surf = ui_gfx.Surface.init(width, height, dst, .gray4);
        self.drawSpreadSlot(cbz, slot, hook, bufs, .{}, false, &surf, surf.bounds()) catch {
            cache.invalidateBook(book_tag);
            return false;
        };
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
    if (entry_offset > archive.len or archive.len - @as(usize, @intCast(entry_offset)) < 30) return error.TruncatedInput;
    const lfh = archive[@intCast(entry_offset)..];
    if (std.mem.readInt(u32, lfh[0..4], .little) != 0x0403_4b50) return error.IoFailed;
    const method = std.mem.readInt(u16, lfh[8..10], .little);
    const data_start: usize = 30 + @as(usize, std.mem.readInt(u16, lfh[26..28], .little)) + std.mem.readInt(u16, lfh[28..30], .little);
    if (data_start > lfh.len or compressed_size > lfh.len - data_start) return error.TruncatedInput;
    const payload = lfh[data_start..][0..compressed_size];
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

/// Populates `cbz` with supported images (probing real width/height) and parses `ComicInfo.xml`.
pub noinline fn indexCbzArchiveWithMeta(cbz: *cbz_mod.CbzAdapter, archive_bytes: []const u8) ?comic_info_mod.ComicInfo {
    const cd = zip_mod.inspectCentralDir(archive_bytes) catch return null;
    cbz.reset();
    var parsed = comic_info_mod.ComicInfo{};
    var comic_off: ?u64 = null;
    var comic_comp_sz: u32 = 0;

    var cur: usize = @intCast(cd.central_dir_offset);
    const cd_end: usize = @min(archive_bytes.len, cur +| @as(usize, @intCast(cd.central_dir_size)));
    var seen: u32 = 0;
    while (cur + 46 <= cd_end and seen < cd.total_records) : (seen += 1) {
        if (std.mem.readInt(u32, archive_bytes[cur..][0..4], .little) != 0x0201_4b50) break;
        const comp_sz = std.mem.readInt(u32, archive_bytes[cur + 20 ..][0..4], .little);
        const name_len: usize = std.mem.readInt(u16, archive_bytes[cur + 28 ..][0..2], .little);
        const extra_len: usize = std.mem.readInt(u16, archive_bytes[cur + 30 ..][0..2], .little);
        const cmt_len: usize = std.mem.readInt(u16, archive_bytes[cur + 32 ..][0..2], .little);
        const lfh_off = std.mem.readInt(u32, archive_bytes[cur + 42 ..][0..4], .little);
        const rec_end = cur + 46 + name_len + extra_len + cmt_len;
        if (rec_end > cd_end) break;
        const name = archive_bytes[cur + 46 .. cur + 46 + name_len];
        cur = rec_end;
        if (name.len == 0 or name[name.len - 1] == '/') continue;
        if (comic_info_mod.isComicInfoName(name)) {
            comic_off = lfh_off;
            comic_comp_sz = comp_sz;
            continue;
        }
        if (isSupportedImageName(name)) {
            cbz.total_archive_images +|= 1;
            const dims = comic_info_mod.probeResidentZipImageDims(archive_bytes, lfh_off, comp_sz);
            cbz.addPage(name, lfh_off, comp_sz, dims.width, dims.height) catch {
                cbz.truncated = true;
            };
        } else if (isKnownUnsupportedImageName(name)) {
            cbz.unsupported_image_count +|= 1;
        }
    }

    if (comic_off) |off| {
        var xml_buf: [4096]u8 = undefined;
        if (readLocalEntry(archive_bytes, off, comic_comp_sz, &xml_buf)) |xml_bytes| {
            parsed = comic_info_mod.parseComicInfoXml(xml_bytes);
            cbz.rtl_explicit = parsed.rtl;
            cbz.comic_is_longstrip = parsed.is_longstrip;
            if (parsed.rtl) |r| cbz.rtl = r;
        } else |_| {}
    }
    return parsed;
}

/// Populates `cbz` with all supported image entries from a resident CBZ ZIP archive.
pub fn indexCbzArchive(cbz: *cbz_mod.CbzAdapter, archive_bytes: []const u8) bool {
    return indexCbzArchiveWithMeta(cbz, archive_bytes) != null;
}

noinline fn matchExt(name: []const u8, exts: []const []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const ext = name[dot..];
    for (exts) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// Returns true for image extensions decoded by `cbz_decoder.zig` (JPEG, PNG, WebP, PGM P5).
pub fn isSupportedImageName(name: []const u8) bool {
    return matchExt(name, &.{ ".jpg", ".jpeg", ".png", ".webp", ".pgm" });
}

/// Returns true for common image extensions not yet decoded (so CBZ open reports honest format error).
pub fn isKnownUnsupportedImageName(name: []const u8) bool {
    return matchExt(name, &.{ ".avif", ".heic", ".heif", ".jxl", ".bmp", ".gif", ".tif", ".tiff" });
}

const test_pgm = "P5\n4 4\n255\n\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";

fn testLfh(comptime method: u16, comptime name: []const u8, comptime payload: []const u8) [30 + name.len + payload.len]u8 {
    var out: [30 + name.len + payload.len]u8 = @splat(0);
    std.mem.writeInt(u32, out[0..4], 0x0403_4b50, .little);
    std.mem.writeInt(u16, out[8..10], method, .little);
    std.mem.writeInt(u16, out[26..28], name.len, .little);
    @memcpy(out[30..][0..name.len], name);
    @memcpy(out[30 + name.len ..][0..payload.len], payload);
    return out;
}

test {
    _ = loupe_mod;
    _ = longstrip_mod;
}

test "cbz_pages readLocalEntry: stored, deflate stored-block, and fault injection" {
    var dst: [64]u8 = undefined;
    const stored = comptime testLfh(0, "p1.pgm", test_pgm);
    try std.testing.expectEqualSlices(u8, test_pgm, try readLocalEntry(&stored, 0, test_pgm.len, &dst));

    const n: u16 = test_pgm.len;
    const defl = [_]u8{ 0x01, @truncate(n), @truncate(n >> 8), @truncate(~n), @truncate(~n >> 8) } ++ test_pgm.*;
    const pad = [_]u8{ 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA };
    const deflated = comptime pad ++ testLfh(8, "p2.pgm", &defl);
    try std.testing.expectEqualSlices(u8, test_pgm, try readLocalEntry(&deflated, pad.len, defl.len, &dst));

    try std.testing.expectError(error.BufferTooSmall, readLocalEntry(&stored, 0, test_pgm.len, dst[0..4]));
    try std.testing.expectError(error.TruncatedInput, readLocalEntry(&stored, 0, test_pgm.len + 1, &dst));
    try std.testing.expectError(error.TruncatedInput, readLocalEntry(&stored, stored.len, 0, &dst));
    try std.testing.expectError(error.IoFailed, readLocalEntry(&(pad ++ stored), 0, 1, &dst));
    const bad_method = comptime testLfh(12, "p.pgm", test_pgm);
    try std.testing.expectError(error.UnsupportedFormat, readLocalEntry(&bad_method, 0, test_pgm.len, &dst));
}

test "cbz_pages renderer: mock SD loader spread, resident archive fallback, and unbound/failed states" {
    const MockSd = struct {
        calls: u32 = 0,
        fn read(ctx: ?*anyopaque, _: u64, _: u32, dst: []u8) DecodeError![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (dst.len < test_pgm.len) return error.BufferTooSmall;
            @memcpy(dst[0..test_pgm.len], test_pgm);
            return dst[0..test_pgm.len];
        }
    };
    var cbz = cbz_mod.CbzAdapter.init(true);
    cbz.setSpreadMode(.dual_auto);
    try cbz.addPage("p0.pgm", 0, test_pgm.len, 0, 0);
    try cbz.addPage("p1.pgm", 0, test_pgm.len, 0, 0);
    try cbz.addPage("p2.pgm", 0, test_pgm.len, 0, 0);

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
    const archive = comptime testLfh(0, "p0.pgm", test_pgm);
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

test "Gray4PageCache caches decoded CBZ spreads, supports N+1 prefetch, LRU eviction, and generation invalidation" {
    const MockSd = struct {
        calls: u32 = 0,
        fn read(ctx: ?*anyopaque, _: u64, _: u32, dst: []u8) DecodeError![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            @memcpy(dst[0..test_pgm.len], test_pgm);
            return dst[0..test_pgm.len];
        }
    };
    var cbz = cbz_mod.CbzAdapter.init(true);
    try cbz.addPage("p0.pgm", 0, test_pgm.len, 0, 0);
    try cbz.addPage("p1.pgm", 0, test_pgm.len, 0, 0);
    try cbz.addPage("p2.pgm", 0, test_pgm.len, 0, 0);

    var backing: [2 * (64 * 32)]u8 = @splat(0);
    var cache = Gray4PageCache{};
    cache.attachBacking(&backing, 64 * 32);
    try std.testing.expectEqual(@as(usize, 2), cache.slot_count);

    var px: [64 * 32]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(64, 64, &px, .gray4);
    var io: [256]u8 = undefined;
    var g8: [256]u8 = undefined;
    var sd = MockSd{};
    var r = CbzPageRenderer{
        .loader = .{ .ctx = &sd, .read_entry = MockSd.read },
        .bufs = .{ .io_scratch = &io, .gray8_scratch = &g8 },
        .page_cache = &cache,
    };

    // Speculatively prefetch spread 0 -> subsequent renderSpread hits cache with 0 extra SD reads!
    try std.testing.expect(r.prefetchSpread(&cbz, 0, 64, 64));
    const calls_after_prefetch = sd.calls;
    try std.testing.expectEqual(@as(u32, 1), calls_after_prefetch);
    try std.testing.expect(r.renderSpread(&cbz, 0, &surf, surf.bounds()));
    try std.testing.expectEqual(calls_after_prefetch, sd.calls);
    try std.testing.expectEqual(@as(u32, 1), cache.hits);

    // Generation bump invalidates stale cached spread cleanly.
    r.bumpGeneration();
    try std.testing.expect(r.renderSpread(&cbz, 0, &surf, surf.bounds()));
    try std.testing.expectEqual(calls_after_prefetch + 1, sd.calls);
}

test "RA8FW-2427 & RA8FW-2428: indexCbzArchiveWithMeta probes real image dims and parses ComicInfo.xml" {
    const img_data = "P5\n1200 1800\n255\n";
    const xml_data = "<ComicInfo><Series>Saga</Series><Manga>No</Manga></ComicInfo>";
    var zip_buf: [512]u8 = @splat(0);
    var pos: usize = 0;

    // LFH 0: p01.pgm (stored)
    const lfh0 = pos;
    const nm0 = "p01.pgm";
    std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0403_4b50, .little);
    std.mem.writeInt(u32, zip_buf[pos + 18 ..][0..4], img_data.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 22 ..][0..4], img_data.len, .little);
    std.mem.writeInt(u16, zip_buf[pos + 26 ..][0..2], nm0.len, .little);
    pos += 30;
    @memcpy(zip_buf[pos..][0..nm0.len], nm0);
    pos += nm0.len;
    @memcpy(zip_buf[pos..][0..img_data.len], img_data);
    pos += img_data.len;

    // LFH 1: ComicInfo.xml (stored)
    const lfh1 = pos;
    const nm1 = "ComicInfo.xml";
    std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0403_4b50, .little);
    std.mem.writeInt(u32, zip_buf[pos + 18 ..][0..4], xml_data.len, .little);
    std.mem.writeInt(u32, zip_buf[pos + 22 ..][0..4], xml_data.len, .little);
    std.mem.writeInt(u16, zip_buf[pos + 26 ..][0..2], nm1.len, .little);
    pos += 30;
    @memcpy(zip_buf[pos..][0..nm1.len], nm1);
    pos += nm1.len;
    @memcpy(zip_buf[pos..][0..xml_data.len], xml_data);
    pos += xml_data.len;

    // Central directory
    const cd_start = pos;
    inline for (.{ .{ nm0, img_data.len, lfh0 }, .{ nm1, xml_data.len, lfh1 } }) |item| {
        std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0201_4b50, .little);
        std.mem.writeInt(u32, zip_buf[pos + 20 ..][0..4], item[1], .little);
        std.mem.writeInt(u32, zip_buf[pos + 24 ..][0..4], item[1], .little);
        std.mem.writeInt(u16, zip_buf[pos + 28 ..][0..2], item[0].len, .little);
        std.mem.writeInt(u32, zip_buf[pos + 42 ..][0..4], @intCast(item[2]), .little);
        pos += 46;
        @memcpy(zip_buf[pos..][0..item[0].len], item[0]);
        pos += item[0].len;
    }
    const cd_size = pos - cd_start;

    // EOCD
    std.mem.writeInt(u32, zip_buf[pos..][0..4], 0x0605_4b50, .little);
    std.mem.writeInt(u16, zip_buf[pos + 8 ..][0..2], 2, .little);
    std.mem.writeInt(u16, zip_buf[pos + 10 ..][0..2], 2, .little);
    std.mem.writeInt(u32, zip_buf[pos + 12 ..][0..4], @intCast(cd_size), .little);
    std.mem.writeInt(u32, zip_buf[pos + 16 ..][0..4], @intCast(cd_start), .little);
    pos += 22;

    var cbz = cbz_mod.CbzAdapter.init(true);
    const meta = indexCbzArchiveWithMeta(&cbz, zip_buf[0..pos]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), cbz.page_count);
    try std.testing.expectEqual(@as(u16, 1200), cbz.pages[0].width_px);
    try std.testing.expectEqual(@as(u16, 1800), cbz.pages[0].height_px);
    try std.testing.expectEqual(@as(?bool, false), meta.rtl);
    try std.testing.expect(!cbz.rtl);
    try std.testing.expectEqualStrings("Saga", meta.series());
}

test "RA8FW-2423 & RA8FW-2424: WebP supported extension and honest decode error formatting" {
    try std.testing.expect(isSupportedImageName("001.webp"));
    try std.testing.expect(isSupportedImageName("page_02.WEBP"));
    try std.testing.expect(isKnownUnsupportedImageName("003.avif"));
    try std.testing.expect(!isSupportedImageName("003.avif"));

    var r = CbzPageRenderer{
        .last_error = error.BufferTooSmall,
        .last_error_info = .{ .err = error.BufferTooSmall, .format = .jpeg, .width = 1600, .height = 2400 },
    };
    var buf: [96]u8 = undefined;
    const msg = r.formatErrorMessage(&buf);
    try std.testing.expectEqualStrings("Decode buffer too small (1600x2400 JPEG)", msg);
    try std.testing.expect(std.mem.indexOf(u8, msg, "Book file not loaded") == null);
}
