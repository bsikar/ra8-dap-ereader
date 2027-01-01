//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding PDF 1.7/2.0 and DjVu page renderer powered by
//! `fw_pdf` (`bsikar/fw-pdf`). Supports both resident byte slices and >2 MiB
//! streaming random-access files over `BlockReadHook`, paged >65,536-object
//! XRef tables, explicit `/Encrypt` detection + password authentication,
//! PDF/DjVu TOC outline extraction, auto-crop margin detection, 2-column &
//! 4-quadrant reading viewports, and extracted text reflow mode.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_pdf = @import("fw_pdf");
const cbz_pages = @import("cbz_pages.zig");
const reader_mod = @import("reader.zig");
const zoom_blit = @import("zoom_blit.zig");
const pdf_xref = @import("pdf_xref.zig");
const pdf_stream = @import("pdf_stream.zig");
const djvu_stream = @import("djvu_stream.zig");
const pdf_reading = @import("pdf_reading.zig");
const image_enhance = @import("image_enhance.zig");

pub const PdfError = pdf_xref.PdfError;
pub const ImageEnhanceSettings = image_enhance.ImageEnhanceSettings;
pub const ImageDitherMode = image_enhance.ImageDitherMode;
pub const blitBandToSurface = image_enhance.blitBandToSurface;
pub const blitBandToSurfaceEnhanced = image_enhance.blitBandToSurfaceEnhanced;
pub const BlockReadHook = pdf_xref.BlockReadHook;
pub const SliceBlockSource = pdf_xref.SliceBlockSource;
pub const PagedXrefIndex = pdf_xref.PagedXrefIndex;
pub const StreamingPdfDocument = pdf_stream.StreamingPdfDocument;
pub const StreamingDjVuDocument = djvu_stream.StreamingDjVuDocument;
pub const EncryptionStatus = pdf_reading.EncryptionStatus;
pub const PageNavMode = pdf_reading.PageNavMode;
pub const PdfTocEntry = pdf_reading.PdfTocEntry;
pub const NavStepResult = pdf_reading.NavStepResult;
pub const PageLayoutInfo = pdf_reading.PageLayoutInfo;

pub const ActiveDocKind = enum(u8) {
    none = 0,
    pdf = 1,
    djvu = 2,
};

/// Caller-owned SDRAM scratch buffers (must not alias the loaded document bytes).
/// - `band_scratch`: holds one horizontal grayscale strip (`rect.w * band_h` bytes).
/// - `work_scratch`: carved into `[]fw_pdf.XrefEntry`, page content stream buffer,
///   streaming page staging buffer, and `fw_pdf` filter/rasterizer scratch.
pub const PdfRenderBuffers = struct {
    band_scratch: []u8,
    work_scratch: []u8,
    content_scratch: []u8 = &.{},
    fs_error_buf: ?[]i16 = null,
};

pub const OpenSummary = struct {
    page_count: u32 = 1,
    title_buf: [96]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [64]u8 = @splat(0),
    author_len: u8 = 0,
    is_encrypted: bool = false,
    needs_password: bool = false,
    is_streaming: bool = false,
    toc_count: u16 = 0,

    pub fn title(self: *const OpenSummary) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const OpenSummary) []const u8 {
        return self.author_buf[0..self.author_len];
    }
};

/// Lifted from 1024 to 65,536 entries for resident SDRAM XRef tables; documents
/// exceeding caller scratch capacity seamlessly fall back to `PagedXrefIndex`.
pub const max_xref_entries: usize = 65_536;
const max_probe_w: u32 = 128;
const max_probe_h: u32 = 160;

const StreamPdfRenderFn = *const fn (*PdfPageRenderer, u32, pdf_reading.NormalizedViewport, reader_mod.ZoomState, PdfRenderBuffers, u32, u32, u32, *ui_gfx.Surface, ui_gfx.Rect) bool;
const StreamDjvuRenderFn = *const fn (*PdfPageRenderer, u32, pdf_reading.NormalizedViewport, reader_mod.ZoomState, PdfRenderBuffers, u32, u32, u32, *ui_gfx.Surface, ui_gfx.Rect) bool;
const ModeViewportFn = *const fn (*PdfPageRenderer, u32, *u8) pdf_reading.NormalizedViewport;
const ReflowRenderFn = *const fn (*PdfPageRenderer, u32, u64, *ui_gfx.Surface, ui_gfx.Rect) bool;

pub const PdfPageRenderer = struct {
    kind: ActiveDocKind = .none,
    bufs: ?PdfRenderBuffers = null,
    pdf_doc: ?fw_pdf.Document = null,
    djvu_doc: ?fw_pdf.DjVuDocument = null,
    pdf_stream_doc: ?StreamingPdfDocument = null,
    djvu_stream_doc: ?StreamingDjVuDocument = null,
    stream_hook: ?BlockReadHook = null,
    resident_stream_data: []const u8 = &.{},
    stream_pdf_render_fn: ?StreamPdfRenderFn = null,
    stream_djvu_render_fn: ?StreamDjvuRenderFn = null,
    mode_viewport_fn: ?ModeViewportFn = null,
    reflow_render_fn: ?ReflowRenderFn = null,
    page_count: u32 = 0,
    xref_bytes_reserved: usize = 0,
    page_cache: ?*cbz_pages.Gray4PageCache = null,
    page_generation: u32 = 1,
    cache_book_tag: u64 = 0x5044_4630,
    pages_drawn: u32 = 0,
    last_error: ?PdfError = null,
    encryption_status: EncryptionStatus = .none,
    nav_mode: PageNavMode = .full_page,
    auto_crop_margins: bool = false,
    sub_viewport_index: u8 = 0,
    sub_viewport_count: u8 = 1,
    vertical_panes_per_col: u8 = 2,
    crop_padding_px: u32 = 4,
    white_threshold: u8 = 240,
    reflow_font: ui_gfx.FontId = .serif_20,
    toc_entries: [pdf_reading.max_pdf_toc_entries]PdfTocEntry = undefined,
    toc_count: usize = 0,
    layout_cache: PageLayoutInfo = .{},
    enhance: image_enhance.ImageEnhanceSettings = .{},
    fs_error_buf: [image_enhance.fs_error_buf_len]i16 = @splat(0),

    pub fn setEnhance(self: *PdfPageRenderer, settings: image_enhance.ImageEnhanceSettings) void {
        var norm = settings;
        norm.normalize();
        self.enhance = norm;
        self.bumpGeneration();
    }

    pub fn setDitherMode(self: *PdfPageRenderer, mode: image_enhance.ImageDitherMode) void {
        self.enhance.dither_mode = mode;
        self.bumpGeneration();
    }

    fn effectiveFsBuf(self: *PdfPageRenderer) []i16 {
        if (self.bufs) |b| if (b.fs_error_buf) |eb| return eb;
        return &self.fs_error_buf;
    }

    pub fn bumpGeneration(self: *PdfPageRenderer) void {
        self.page_generation +%= 1;
        if (self.page_generation == 0) self.page_generation = 1;
        self.layout_cache.valid = false;
    }

    pub fn close(self: *PdfPageRenderer) void {
        self.kind = .none;
        self.pdf_doc = null;
        self.djvu_doc = null;
        self.pdf_stream_doc = null;
        self.djvu_stream_doc = null;
        self.stream_hook = null;
        self.resident_stream_data = &.{};
        self.stream_pdf_render_fn = null;
        self.stream_djvu_render_fn = null;
        self.page_count = 0;
        self.xref_bytes_reserved = 0;
        self.last_error = null;
        self.encryption_status = .none;
        self.sub_viewport_index = 0;
        self.sub_viewport_count = 1;
        self.toc_count = 0;
        self.layout_cache = .{};
        self.bumpGeneration();
    }

    pub fn isOpen(self: *const PdfPageRenderer) bool {
        return self.kind != .none and self.page_count > 0;
    }

    pub fn isStreaming(self: *const PdfPageRenderer) bool {
        return self.pdf_stream_doc != null or self.djvu_stream_doc != null;
    }

    pub fn isEncrypted(self: *const PdfPageRenderer) bool {
        return self.encryption_status != .none;
    }

    pub fn needsPassword(self: *const PdfPageRenderer) bool {
        return self.encryption_status == .password_required;
    }

    pub fn statusMessage(self: *const PdfPageRenderer) []const u8 {
        if (self.encryption_status != .none) {
            return pdf_reading.encryptionStatusText(self.encryption_status);
        }
        if (self.last_error) |err| {
            return switch (err) {
                error.EncryptedPdf => "Password-protected PDF (unlock required)",
                error.InvalidPassword => "Incorrect PDF password",
                error.UnsupportedEncryption => "Unsupported PDF encryption (DRM)",
                error.BufferTooSmall => "PDF/DjVu buffer too small",
                error.StreamReadError => "Failed reading streamed document",
                else => "Invalid PDF or DjVu document",
            };
        }
        return if (self.isOpen()) "Document ready" else "No document open";
    }

    pub fn tocSlice(self: *const PdfPageRenderer) []const PdfTocEntry {
        return self.toc_entries[0..self.toc_count];
    }

    pub fn extractToc(self: *const PdfPageRenderer, out: []PdfTocEntry) usize {
        const take = @min(self.toc_count, out.len);
        @memcpy(out[0..take], self.toc_entries[0..take]);
        return take;
    }

    pub fn populateReaderToc(self: *const PdfPageRenderer, engine: *reader_mod.ReaderEngine) usize {
        return pdf_reading.populateReaderToc(self.tocSlice(), engine);
    }

    pub fn setNavMode(self: *PdfPageRenderer, mode: PageNavMode) void {
        if (self.nav_mode != mode) {
            self.nav_mode = mode;
            self.sub_viewport_index = 0;
            self.sub_viewport_count = 1;
            if (mode == .pdf_reflow) {
                self.reflow_render_fn = &renderReflowPage;
            } else if (mode != .full_page) {
                self.mode_viewport_fn = &computeActiveModeViewport;
            }
            self.bumpGeneration();
        }
    }

    pub fn setAutoCropMargins(self: *PdfPageRenderer, enabled: bool) void {
        if (self.auto_crop_margins != enabled) {
            self.auto_crop_margins = enabled;
            if (enabled) self.mode_viewport_fn = &computeActiveModeViewport;
            self.bumpGeneration();
        }
    }

    pub fn setSubViewport(self: *PdfPageRenderer, idx: u8) void {
        self.sub_viewport_index = idx;
    }

    pub fn advanceSubViewport(self: *PdfPageRenderer, current_page: u32) NavStepResult {
        const res = pdf_reading.stepSubViewportForward(current_page, self.page_count, self.sub_viewport_index, self.sub_viewport_count);
        self.sub_viewport_index = res.sub_viewport;
        return res;
    }

    pub fn retreatSubViewport(self: *PdfPageRenderer, current_page: u32) NavStepResult {
        const res = pdf_reading.stepSubViewportBackward(current_page, self.sub_viewport_index, self.sub_viewport_count);
        self.sub_viewport_index = res.sub_viewport;
        return res;
    }

    /// Opens a resident PDF byte slice using caller-owned `bufs.work_scratch`.
    /// Explicitly detects `/Encrypt` and lifts the XRef table cap to 65,536
    /// entries for SDRAM buffers (use `openPdfStream` or `openPdfPaged` for
    /// >2 MiB or >scratch-sized XRef tables).
    pub noinline fn openPdf(self: *PdfPageRenderer, data: []const u8) PdfError!OpenSummary {
        self.close();
        const bufs = self.bufs orelse return error.BufferTooSmall;
        const carved = pdf_reading.carveXrefAndWork(bufs.work_scratch, max_xref_entries) orelse return error.BufferTooSmall;

        const doc = fw_pdf.Document.open(data, carved.xref, carved.work) catch |err| {
            if (err == error.UnsupportedEncryption or pdf_xref.detectTrailerEncrypt(data)) {
                self.encryption_status = .unsupported_encryption;
                self.last_error = error.EncryptedPdf;
                return error.EncryptedPdf;
            }
            self.last_error = err;
            return err;
        };

        if (doc.isEncrypted()) {
            if (!doc.isAuthenticated()) {
                self.pdf_doc = doc;
                self.xref_bytes_reserved = carved.reserved_bytes;
                self.encryption_status = .password_required;
                self.last_error = error.EncryptedPdf;
                return error.EncryptedPdf;
            }
            self.encryption_status = .unlocked_empty_password;
        }

        return self.finalizeResidentPdf(doc, carved.reserved_bytes, carved.work);
    }

    /// Opens a resident PDF byte slice via the paged XRef fallback path when
    /// object counts exceed caller scratch capacity.
    pub noinline fn openPdfPaged(self: *PdfPageRenderer, data: []const u8) PdfError!OpenSummary {
        return self.openPdf(data) catch |err| {
            if (err == error.LimitExceeded) {
                const bufs = self.bufs orelse return error.BufferTooSmall;
                return self.openResidentPdfPagedFallback(data, bufs.work_scratch);
            }
            return err;
        };
    }

    /// Opens a >2 MiB PDF over random-access `BlockReadHook` without slurping
    /// the whole file into RAM. Uses `PagedXrefIndex` (supports >65,536 objects).
    pub noinline fn openPdfStream(self: *PdfPageRenderer, hook: BlockReadHook) PdfError!OpenSummary {
        self.close();
        const bufs = self.bufs orelse return error.BufferTooSmall;
        if (bufs.work_scratch.len < 4096) return error.BufferTooSmall;

        self.pdf_stream_doc = .{};
        self.stream_hook = hook;
        self.stream_pdf_render_fn = &renderStreamingPdfBands;
        const sdoc = &self.pdf_stream_doc.?;
        sdoc.open(hook, bufs.work_scratch) catch |err| {
            self.encryption_status = sdoc.encryption_status;
            self.last_error = err;
            if (err != error.EncryptedPdf) {
                self.pdf_stream_doc = null;
                self.stream_hook = null;
                self.stream_pdf_render_fn = null;
            }
            return err;
        };
        return self.finalizeStreamingPdf(hook, bufs.work_scratch);
    }

    /// Authenticates a staged password-protected resident or streaming PDF.
    pub noinline fn authenticatePdf(self: *PdfPageRenderer, password: []const u8) PdfError!OpenSummary {
        const bufs = self.bufs orelse return error.BufferTooSmall;
        if (self.pdf_doc) |*doc| {
            if (self.xref_bytes_reserved > bufs.work_scratch.len) return error.BufferTooSmall;
            doc.authenticate(password) catch |err| {
                self.last_error = err;
                return err;
            };
            self.encryption_status = .unlocked_user_password;
            const work = bufs.work_scratch[self.xref_bytes_reserved..];
            return self.finalizeResidentPdf(doc.*, self.xref_bytes_reserved, work);
        }
        if (self.pdf_stream_doc) |*sdoc| {
            var slice_src = SliceBlockSource.init(self.resident_stream_data);
            const hook = self.activePdfHook(&slice_src) orelse return error.StreamReadError;
            sdoc.authenticate(hook, password, bufs.work_scratch) catch |err| {
                self.last_error = err;
                return err;
            };
            self.encryption_status = sdoc.encryption_status;
            return self.finalizeStreamingPdf(hook, bufs.work_scratch);
        }
        return error.EncryptedPdf;
    }

    /// Opens a resident DjVu (`AT&TFORM...DJVU`/`DJVM`) byte slice.
    pub noinline fn openDjvu(self: *PdfPageRenderer, data: []const u8) PdfError!OpenSummary {
        self.close();
        const doc = try fw_pdf.DjVuDocument.open(data);
        if (doc.page_count == 0) return error.InvalidDjVu;
        self.kind = .djvu;
        self.djvu_doc = doc;
        self.page_count = @intCast(doc.page_count);
        self.last_error = null;
        return .{ .page_count = self.page_count };
    }

    /// Opens a >2 MiB or >64-page DjVu over random-access `BlockReadHook` without
    /// slurping the file into RAM.
    pub noinline fn openDjvuStream(self: *PdfPageRenderer, hook: BlockReadHook) PdfError!OpenSummary {
        self.close();
        const bufs = self.bufs orelse return error.BufferTooSmall;
        const sdoc = try StreamingDjVuDocument.open(hook);
        self.kind = .djvu;
        self.djvu_stream_doc = sdoc;
        self.stream_hook = hook;
        self.stream_djvu_render_fn = &renderStreamingDjvuBands;
        self.page_count = sdoc.page_count;
        self.toc_count = sdoc.extractOutlines(hook, &self.toc_entries, bufs.work_scratch);
        self.last_error = null;
        return .{
            .page_count = self.page_count,
            .is_streaming = true,
            .toc_count = @intCast(self.toc_count),
        };
    }

    /// Runs `fw_pdf.PageLayoutScanner` at fast probe resolution on `page_index`
    /// to detect ink crop bounds and 2-column article gutters (cached per page).
    pub noinline fn detectPageLayout(self: *PdfPageRenderer, page_index: u32) ?PageLayoutInfo {
        if (self.kind == .none or page_index >= self.page_count) return null;
        if (self.layout_cache.valid and
            self.layout_cache.generation == self.page_generation and
            self.layout_cache.page_index == page_index)
        {
            return self.layout_cache;
        }
        const bufs = self.bufs orelse return null;
        const probe_w: u32 = @min(max_probe_w, @as(u32, @intCast(@min(bufs.band_scratch.len, max_probe_w))));
        if (probe_w < 16) return null;
        const probe_h: u32 = max_probe_h;
        const max_band_h: u32 = @intCast(@min(@as(usize, probe_h), bufs.band_scratch.len / @as(usize, probe_w)));
        if (max_band_h == 0) return null;

        var scanner = fw_pdf.PageLayoutScanner.init(probe_w, probe_h, self.white_threshold);
        if (!self.scanPageIntoLayoutScanner(page_index, probe_w, probe_h, max_band_h, &scanner)) {
            return null;
        }

        self.layout_cache = .{
            .valid = true,
            .generation = self.page_generation,
            .page_index = page_index,
            .probe_w = probe_w,
            .probe_h = probe_h,
            .crop = scanner.computeCrop(self.crop_padding_px),
            .article = scanner.detectArticleColumns(self.crop_padding_px),
        };
        return self.layout_cache;
    }

    /// Extracts UTF-8 reflow text from `page_index` (PDF content stream or DjVu `TXTa`).
    pub noinline fn extractPageReflowText(
        self: *PdfPageRenderer,
        page_index: u32,
        out_utf8: []u8,
    ) PdfError![]u8 {
        if (self.kind == .none or page_index >= self.page_count) return error.PageOutOfRange;
        const bufs = self.bufs orelse return error.BufferTooSmall;
        switch (self.kind) {
            .none => return error.PageOutOfRange,
            .pdf => {
                if (self.pdf_doc) |*doc| {
                    if (self.xref_bytes_reserved > bufs.work_scratch.len) return error.BufferTooSmall;
                    const rem = bufs.work_scratch[self.xref_bytes_reserved..];
                    const split = pdf_reading.splitContentAndWork(bufs.content_scratch, rem) orelse return error.BufferTooSmall;
                    const pg = try fw_pdf.pages.getPage(doc, page_index, split.work);
                    return fw_pdf.extractReflowText(doc, pg, out_utf8, split.content, split.work);
                }
                if (self.pdf_stream_doc) |*sdoc| {
                    var slice_src = SliceBlockSource.init(self.resident_stream_data);
                    const hook = self.activePdfHook(&slice_src) orelse return error.StreamReadError;
                    const parts = pdf_reading.partitionStreamWork(bufs.work_scratch, bufs.content_scratch) orelse return error.BufferTooSmall;
                    const mini = try sdoc.materializePageMiniPdf(hook, page_index, parts.mini_pdf, parts.work);
                    const doc = try fw_pdf.Document.open(mini, parts.mini_xref, parts.work);
                    const pg = try fw_pdf.pages.getPage(&doc, 0, parts.work);
                    return fw_pdf.extractReflowText(&doc, pg, out_utf8, parts.content, parts.work);
                }
                return error.PageOutOfRange;
            },
            .djvu => {
                if (self.djvu_doc) |*doc| {
                    const pg = try doc.getPage(page_index);
                    const raw = pg.txta orelse return out_utf8[0..0];
                    const take = @min(raw.len, out_utf8.len);
                    @memcpy(out_utf8[0..take], raw[0..take]);
                    return out_utf8[0..take];
                }
                if (self.djvu_stream_doc) |*sdoc| {
                    const hook = self.stream_hook orelse return error.StreamReadError;
                    return sdoc.extractPageText(hook, page_index, out_utf8, bufs.work_scratch);
                }
                return error.PageOutOfRange;
            },
        }
    }

    /// Renders `page_index` at 100% zoom into `rect` on `surf`.
    pub noinline fn renderPage(
        self: *PdfPageRenderer,
        page_index: u32,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        return self.renderPageZoomed(page_index, .{}, surf, rect);
    }

    /// Renders `page_index` into `rect` on `surf` honoring `nav_mode` (auto-crop,
    /// 2-column split, 4-quadrant, fit-width, text reflow) and `zoom`.
    pub noinline fn renderPageZoomed(
        self: *PdfPageRenderer,
        page_index: u32,
        zoom: reader_mod.ZoomState,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        if (self.kind == .none or page_index >= self.page_count) return false;
        if (rect.w == 0 or rect.h == 0) return false;
        const mode_tag: u64 = (@as(u64, @backingInt(self.nav_mode)) << 40) ^
            (@as(u64, @intFromBool(self.auto_crop_margins)) << 36) ^
            (@as(u64, self.sub_viewport_index) << 28);
        const doc_tag = self.cache_book_tag ^ (@as(u64, @backingInt(self.kind)) << 48) ^ mode_tag ^ self.page_count ^ zoom_blit.zoomCacheTag(zoom) ^ self.enhance.cacheHash();
        if (self.page_cache) |cache| {
            if (cache.lookup(doc_tag, page_index, self.page_generation, rect.w, rect.h)) |cached_px| {
                if (cbz_pages.Gray4PageCache.blitToSurface(cached_px, rect.w, rect.h, surf, rect)) {
                    self.last_error = null;
                    self.pages_drawn +|= 1;
                    return true;
                }
            }
        }

        if (self.nav_mode == .pdf_reflow) {
            if (self.reflow_render_fn) |rf| {
                if (rf(self, page_index, doc_tag, surf, rect)) return true;
            }
        }

        // Compute active normalized viewport for auto-crop / 2-col / 4-quadrant / fit-width.
        var norm = pdf_reading.NormalizedViewport{};
        var sub_cnt: u8 = 1;
        if (self.auto_crop_margins or (self.nav_mode != .full_page and self.nav_mode != .pdf_reflow)) {
            if (self.mode_viewport_fn) |mf| {
                norm = mf(self, page_index, &sub_cnt);
            }
        }
        self.sub_viewport_count = sub_cnt;

        const bufs = self.bufs orelse return false;
        const dst_w: u32 = rect.w;
        const dst_h: u32 = rect.h;
        if (bufs.band_scratch.len < dst_w) {
            self.last_error = error.BufferTooSmall;
            return false;
        }
        const max_band_h: u32 = @intCast(@min(@as(usize, dst_h), bufs.band_scratch.len / @as(usize, dst_w)));
        if (max_band_h == 0) return false;

        switch (self.kind) {
            .none => return false,
            .pdf => {
                if (!self.renderPdfBands(page_index, norm, zoom, bufs, dst_w, dst_h, max_band_h, surf, rect)) {
                    return false;
                }
            },
            .djvu => {
                if (!self.renderDjvuBands(page_index, norm, zoom, bufs, dst_w, dst_h, max_band_h, surf, rect)) {
                    return false;
                }
            },
        }

        self.captureToPageCache(doc_tag, page_index, surf, rect);
        self.last_error = null;
        self.pages_drawn +|= 1;
        return true;
    }

    /// Speculatively render page `page_index` (e.g. N+1 or N-1) into the SDRAM `Gray4PageCache`.
    pub noinline fn prefetchPage(self: *PdfPageRenderer, page_index: u32, width: u16, height: u16) bool {
        const cache = self.page_cache orelse return false;
        if (!cache.isAttached() or self.kind == .none or page_index >= self.page_count or width == 0 or height == 0) return false;
        const mode_tag: u64 = (@as(u64, @backingInt(self.nav_mode)) << 40) ^
            (@as(u64, @intFromBool(self.auto_crop_margins)) << 36) ^
            (@as(u64, self.sub_viewport_index) << 28);
        const doc_tag = self.cache_book_tag ^ (@as(u64, @backingInt(self.kind)) << 48) ^ mode_tag ^ self.page_count ^ zoom_blit.zoomCacheTag(.{}) ^ self.enhance.cacheHash();
        if (cache.lookup(doc_tag, page_index, self.page_generation, width, height) != null) return true;
        const needed = ui_gfx.Surface.bytesPerRow(width, .gray4) * @as(usize, height);
        const dst = cache.allocSlot(doc_tag, page_index, self.page_generation, width, height, needed) orelse return false;
        @memset(dst, 0xFF);
        var surf = ui_gfx.Surface.init(width, height, dst, .gray4);
        const saved_cache = self.page_cache;
        self.page_cache = null;
        defer self.page_cache = saved_cache;
        if (!self.renderPage(page_index, &surf, surf.bounds())) {
            cache.invalidateBook(doc_tag);
            return false;
        }
        return true;
    }

    fn activePdfHook(self: *const PdfPageRenderer, slice_src: *SliceBlockSource) ?BlockReadHook {
        if (self.stream_hook) |h| return h;
        if (self.resident_stream_data.len > 0) return slice_src.hook();
        return null;
    }

    fn openResidentPdfPagedFallback(self: *PdfPageRenderer, data: []const u8, work_scratch: []u8) PdfError!OpenSummary {
        var slice_src = SliceBlockSource.init(data);
        const hook = slice_src.hook();
        self.pdf_stream_doc = .{};
        self.resident_stream_data = data;
        self.stream_pdf_render_fn = &renderStreamingPdfBands;
        const sdoc = &self.pdf_stream_doc.?;
        sdoc.open(hook, work_scratch) catch |err| {
            self.encryption_status = sdoc.encryption_status;
            self.last_error = err;
            if (err != error.EncryptedPdf) {
                self.pdf_stream_doc = null;
                self.resident_stream_data = &.{};
                self.stream_pdf_render_fn = null;
            }
            return err;
        };
        return self.finalizeStreamingPdf(hook, work_scratch);
    }

    fn finalizeResidentPdf(
        self: *PdfPageRenderer,
        doc: fw_pdf.Document,
        reserved_bytes: usize,
        work: []u8,
    ) PdfError!OpenSummary {
        const total = try fw_pdf.pages.countPages(&doc, work);
        if (total == 0) return error.PageOutOfRange;

        var summary = OpenSummary{
            .page_count = total,
            .is_encrypted = doc.isEncrypted(),
            .needs_password = false,
            .is_streaming = false,
        };
        if (fw_pdf.pages.extractMetadata(&doc, work)) |meta| {
            summary.title_len = ui_gfx.copyUtf8Trunc(&summary.title_buf, meta.title.slice());
            summary.author_len = ui_gfx.copyUtf8Trunc(&summary.author_buf, meta.author.slice());
        } else |_| {}

        self.toc_count = pdf_reading.extractResidentPdfToc(&doc, &self.toc_entries, work);
        summary.toc_count = @intCast(self.toc_count);

        self.kind = .pdf;
        self.pdf_doc = doc;
        self.page_count = total;
        self.xref_bytes_reserved = reserved_bytes;
        self.last_error = null;
        return summary;
    }

    fn finalizeStreamingPdf(self: *PdfPageRenderer, hook: BlockReadHook, work: []u8) PdfError!OpenSummary {
        const sdoc = &self.pdf_stream_doc.?;
        var summary = OpenSummary{
            .page_count = sdoc.page_count,
            .is_encrypted = sdoc.isEncrypted(),
            .needs_password = false,
            .is_streaming = true,
        };
        summary.title_len = ui_gfx.copyUtf8Trunc(&summary.title_buf, sdoc.metadata.title.slice());
        summary.author_len = ui_gfx.copyUtf8Trunc(&summary.author_buf, sdoc.metadata.author.slice());

        self.toc_count = sdoc.extractOutlines(hook, &self.toc_entries, work);
        summary.toc_count = @intCast(self.toc_count);

        self.kind = .pdf;
        self.page_count = sdoc.page_count;
        self.encryption_status = sdoc.encryption_status;
        self.last_error = null;
        return summary;
    }

    fn captureToPageCache(self: *PdfPageRenderer, doc_tag: u64, page_index: u32, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) void {
        if (self.page_cache) |cache| {
            const needed = ui_gfx.Surface.bytesPerRow(rect.w, .gray4) * @as(usize, rect.h);
            if (cache.allocSlot(doc_tag, page_index, self.page_generation, rect.w, rect.h, needed)) |dst| {
                _ = cbz_pages.Gray4PageCache.captureFromSurface(surf, rect, dst);
            }
        }
    }

    noinline fn computeActiveModeViewport(self: *PdfPageRenderer, page_index: u32, sub_cnt: *u8) pdf_reading.NormalizedViewport {
        const layout = self.detectPageLayout(page_index) orelse PageLayoutInfo{};
        return pdf_reading.computeModeViewport(
            self.nav_mode,
            self.auto_crop_margins,
            layout,
            self.sub_viewport_index,
            self.vertical_panes_per_col,
            sub_cnt,
        );
    }

    noinline fn renderReflowPage(self: *PdfPageRenderer, page_index: u32, doc_tag: u64, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) bool {
        var reflow_buf: [4096]u8 = undefined;
        const text = self.extractPageReflowText(page_index, &reflow_buf) catch return false;
        const rr = pdf_reading.renderReflowTextToSurface(text, self.sub_viewport_index, self.reflow_font, surf, rect);
        if (!rr.rendered) return false;
        self.sub_viewport_count = rr.total_sub_pages;
        self.captureToPageCache(doc_tag, page_index, surf, rect);
        self.last_error = null;
        self.pages_drawn +|= 1;
        return true;
    }

    fn scanPageIntoLayoutScanner(
        self: *PdfPageRenderer,
        page_index: u32,
        probe_w: u32,
        probe_h: u32,
        max_band_h: u32,
        scanner: *fw_pdf.PageLayoutScanner,
    ) bool {
        const bufs = self.bufs orelse return false;
        switch (self.kind) {
            .none => return false,
            .pdf => {
                if (self.pdf_doc) |*doc| {
                    if (self.xref_bytes_reserved > bufs.work_scratch.len) return false;
                    const rem = bufs.work_scratch[self.xref_bytes_reserved..];
                    const split = pdf_reading.splitContentAndWork(bufs.content_scratch, rem) orelse return false;
                    const page = fw_pdf.pages.getPage(doc, page_index, split.work) catch return false;
                    return pdf_reading.scanPdfDocBands(doc, page, bufs.band_scratch, probe_w, probe_h, max_band_h, split.content, split.work, scanner);
                }
                if (self.pdf_stream_doc) |*sdoc| {
                    var slice_src = SliceBlockSource.init(self.resident_stream_data);
                    const hook = self.activePdfHook(&slice_src) orelse return false;
                    const parts = pdf_reading.partitionStreamWork(bufs.work_scratch, bufs.content_scratch) orelse return false;
                    const mini = sdoc.materializePageMiniPdf(hook, page_index, parts.mini_pdf, parts.work) catch return false;
                    const doc = fw_pdf.Document.open(mini, parts.mini_xref, parts.work) catch return false;
                    const page = fw_pdf.pages.getPage(&doc, 0, parts.work) catch return false;
                    return pdf_reading.scanPdfDocBands(&doc, page, bufs.band_scratch, probe_w, probe_h, max_band_h, parts.content, parts.work, scanner);
                }
                return false;
            },
            .djvu => {
                if (self.djvu_doc) |*doc| {
                    return pdf_reading.scanDjvuDocBands(doc, page_index, bufs.band_scratch, probe_w, probe_h, max_band_h, bufs.work_scratch, scanner);
                }
                if (self.djvu_stream_doc) |*sdoc| {
                    const hook = self.stream_hook orelse return false;
                    const half = bufs.work_scratch.len / 2;
                    const single = sdoc.loadPageSlice(hook, page_index, bufs.work_scratch[0..half]) catch return false;
                    const doc = fw_pdf.DjVuDocument.open(single) catch return false;
                    return pdf_reading.scanDjvuDocBands(&doc, 0, bufs.band_scratch, probe_w, probe_h, max_band_h, bufs.work_scratch[half..], scanner);
                }
                return false;
            },
        }
    }

    fn renderPdfBands(
        self: *PdfPageRenderer,
        page_index: u32,
        norm: pdf_reading.NormalizedViewport,
        zoom: reader_mod.ZoomState,
        bufs: PdfRenderBuffers,
        dst_w: u32,
        dst_h: u32,
        max_band_h: u32,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        if (self.pdf_doc) |*doc| {
            if (self.xref_bytes_reserved > bufs.work_scratch.len) return false;
            const rem_work = bufs.work_scratch[self.xref_bytes_reserved..];
            const split = pdf_reading.splitContentAndWork(bufs.content_scratch, rem_work) orelse {
                self.last_error = error.BufferTooSmall;
                return false;
            };
            var page = fw_pdf.pages.getPage(doc, page_index, split.work) catch |err| {
                self.last_error = err;
                return false;
            };
            if (!norm.isFull()) {
                page.crop_box = pdf_reading.applyNormalizedViewportToPdfBox(page.crop_box, norm);
            }
            if (zoom.isZoomed()) {
                page.crop_box = zoom_blit.computePdfZoomedCropBox(page.crop_box, page.rotate, zoom, rect.w, rect.h);
            }
            return self.rasterPdfDocToSurface(doc, page, bufs.band_scratch, dst_w, dst_h, max_band_h, split.content, split.work, surf, rect);
        }
        if (self.stream_pdf_render_fn) |sf| {
            return sf(self, page_index, norm, zoom, bufs, dst_w, dst_h, max_band_h, surf, rect);
        }
        return false;
    }

    noinline fn renderStreamingPdfBands(
        self: *PdfPageRenderer,
        page_index: u32,
        norm: pdf_reading.NormalizedViewport,
        zoom: reader_mod.ZoomState,
        bufs: PdfRenderBuffers,
        dst_w: u32,
        dst_h: u32,
        max_band_h: u32,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        if (self.pdf_stream_doc) |*sdoc| {
            var slice_src = SliceBlockSource.init(self.resident_stream_data);
            const hook = self.activePdfHook(&slice_src) orelse return false;
            const parts = pdf_reading.partitionStreamWork(bufs.work_scratch, bufs.content_scratch) orelse {
                self.last_error = error.BufferTooSmall;
                return false;
            };
            const mini = sdoc.materializePageMiniPdf(hook, page_index, parts.mini_pdf, parts.work) catch |err| {
                self.last_error = err;
                return false;
            };
            const doc = fw_pdf.Document.open(mini, parts.mini_xref, parts.work) catch |err| {
                self.last_error = err;
                return false;
            };
            var page = fw_pdf.pages.getPage(&doc, 0, parts.work) catch |err| {
                self.last_error = err;
                return false;
            };
            if (!norm.isFull()) {
                page.crop_box = pdf_reading.applyNormalizedViewportToPdfBox(page.crop_box, norm);
            }
            if (zoom.isZoomed()) {
                page.crop_box = zoom_blit.computePdfZoomedCropBox(page.crop_box, page.rotate, zoom, rect.w, rect.h);
            }
            return self.rasterPdfDocToSurface(&doc, page, bufs.band_scratch, dst_w, dst_h, max_band_h, parts.content, parts.work, surf, rect);
        }
        return false;
    }

    fn rasterPdfDocToSurface(
        self: *PdfPageRenderer,
        doc: *const fw_pdf.Document,
        page: fw_pdf.PageInfo,
        band_scratch: []u8,
        dst_w: u32,
        dst_h: u32,
        max_band_h: u32,
        content_buf: []u8,
        work_buf: []u8,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        var fs = image_enhance.FsDitherState.init(self.effectiveFsBuf(), dst_w);
        var band_y: u32 = 0;
        while (band_y < dst_h) {
            const cur_h: u32 = @min(max_band_h, dst_h - band_y);
            var canvas = fw_pdf.BandCanvas.init(band_scratch, dst_w, band_y, cur_h, dst_h) catch |err| {
                self.last_error = err;
                return false;
            };
            fw_pdf.renderPageBand(doc, page, &canvas, content_buf, work_buf) catch |err| {
                self.last_error = err;
                return false;
            };
            image_enhance.blitBandToSurfaceEnhanced(&canvas, surf, rect, self.enhance, if (fs.active) &fs else null);
            band_y += cur_h;
        }
        return true;
    }

    fn renderDjvuBands(
        self: *PdfPageRenderer,
        page_index: u32,
        norm: pdf_reading.NormalizedViewport,
        zoom: reader_mod.ZoomState,
        bufs: PdfRenderBuffers,
        dst_w: u32,
        dst_h: u32,
        max_band_h: u32,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        if (self.djvu_doc) |*doc| {
            return self.rasterDjvuDocToSurface(doc, page_index, norm, zoom, bufs.band_scratch, bufs.work_scratch, dst_w, dst_h, max_band_h, surf, rect);
        }
        if (self.stream_djvu_render_fn) |sf| {
            return sf(self, page_index, norm, zoom, bufs, dst_w, dst_h, max_band_h, surf, rect);
        }
        return false;
    }

    noinline fn renderStreamingDjvuBands(
        self: *PdfPageRenderer,
        page_index: u32,
        norm: pdf_reading.NormalizedViewport,
        zoom: reader_mod.ZoomState,
        bufs: PdfRenderBuffers,
        dst_w: u32,
        dst_h: u32,
        max_band_h: u32,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        if (self.djvu_stream_doc) |*sdoc| {
            const hook = self.stream_hook orelse return false;
            const half = bufs.work_scratch.len / 2;
            const single = sdoc.loadPageSlice(hook, page_index, bufs.work_scratch[0..half]) catch |err| {
                self.last_error = err;
                return false;
            };
            const doc = fw_pdf.DjVuDocument.open(single) catch |err| {
                self.last_error = err;
                return false;
            };
            return self.rasterDjvuDocToSurface(&doc, 0, norm, zoom, bufs.band_scratch, bufs.work_scratch[half..], dst_w, dst_h, max_band_h, surf, rect);
        }
        return false;
    }

    fn rasterDjvuDocToSurface(
        self: *PdfPageRenderer,
        doc: *const fw_pdf.DjVuDocument,
        page_index: usize,
        norm: pdf_reading.NormalizedViewport,
        zoom: reader_mod.ZoomState,
        band_scratch: []u8,
        work_scratch: []u8,
        dst_w: u32,
        dst_h: u32,
        max_band_h: u32,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        const use_crop = !norm.isFull() or zoom.isZoomed();
        if (use_crop) {
            const scale_pct: u32 = std.math.clamp(@as(u32, zoom.scale_pct), reader_mod.min_zoom_pct, reader_mod.max_zoom_pct);
            const norm_w = @max(@as(f32, 0.1), norm.x1 - norm.x0);
            const norm_h = @max(@as(f32, 0.1), norm.y1 - norm.y0);
            const base_w_f = (@as(f32, @floatFromInt(dst_w)) / norm_w) * (@as(f32, @floatFromInt(scale_pct)) / 100.0);
            const base_h_f = (@as(f32, @floatFromInt(dst_h)) / norm_h) * (@as(f32, @floatFromInt(scale_pct)) / 100.0);
            const scaled_w: u32 = @max(dst_w, @min(@as(u32, 4096), @as(u32, @intFromFloat(@round(base_w_f)))));
            const scaled_h: u32 = @max(dst_h, @min(@as(u32, 4096), @as(u32, @intFromFloat(@round(base_h_f)))));
            if (band_scratch.len >= scaled_w) {
                const z_band_h: u32 = @intCast(@min(@as(usize, dst_h), band_scratch.len / @as(usize, scaled_w)));
                const max_px: u32 = scaled_w -| dst_w;
                const max_py: u32 = scaled_h -| dst_h;
                const crop_px: u32 = @intFromFloat(@round(norm.x0 * @as(f32, @floatFromInt(scaled_w))));
                const crop_py: u32 = @intFromFloat(@round(norm.y0 * @as(f32, @floatFromInt(scaled_h))));
                const zoom_px: u32 = if (zoom.isZoomed()) @intCast(@max(zoom.pan_x, 0)) else 0;
                const zoom_py: u32 = if (zoom.isZoomed()) @intCast(@max(zoom.pan_y, 0)) else 0;
                const px: u32 = @min(crop_px +| zoom_px, max_px);
                const py: u32 = @min(crop_py +| zoom_py, max_py);
                var fs = image_enhance.FsDitherState.init(self.effectiveFsBuf(), dst_w);
                var band_y: u32 = 0;
                while (band_y < dst_h) {
                    const cur_h: u32 = @min(z_band_h, dst_h - band_y);
                    var canvas = fw_pdf.BandCanvas.init(band_scratch, scaled_w, py + band_y, cur_h, scaled_h) catch |err| {
                        self.last_error = err;
                        return false;
                    };
                    doc.renderPageBand(page_index, &canvas, work_scratch) catch |err| {
                        self.last_error = err;
                        return false;
                    };
                    image_enhance.blitBandCroppedToSurfaceEnhanced(&canvas, px, band_y, surf, rect, self.enhance, if (fs.active) &fs else null);
                    band_y += cur_h;
                }
                return true;
            }
        }
        var fs = image_enhance.FsDitherState.init(self.effectiveFsBuf(), dst_w);
        var band_y: u32 = 0;
        while (band_y < dst_h) {
            const cur_h: u32 = @min(max_band_h, dst_h - band_y);
            var canvas = fw_pdf.BandCanvas.init(band_scratch, dst_w, band_y, cur_h, dst_h) catch |err| {
                self.last_error = err;
                return false;
            };
            doc.renderPageBand(page_index, &canvas, work_scratch) catch |err| {
                self.last_error = err;
                return false;
            };
            image_enhance.blitBandToSurfaceEnhanced(&canvas, surf, rect, self.enhance, if (fs.active) &fs else null);
            band_y += cur_h;
        }
        return true;
    }
};

test "pdf_pages wires all PDF/DjVu streaming, paged xref, and smart reading submodule tests" {
    _ = pdf_xref;
    _ = pdf_stream;
    _ = djvu_stream;
    _ = pdf_reading;
    try std.testing.expect(max_xref_entries >= 65_536);
}

test "PdfPageRenderer opens and renders real PDF 1.7 document into ui_gfx.Surface via fw_pdf (M5)" {
    var buf: [2048]u8 = undefined;
    var pos: usize = 0;
    const append = struct {
        fn put(dst: []u8, cursor: *usize, s: []const u8) void {
            @memcpy(dst[cursor.* .. cursor.* + s.len], s);
            cursor.* += s.len;
        }
    }.put;

    append(&buf, &pos, "%PDF-1.7\n");
    const off1 = pos;
    append(&buf, &pos, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = pos;
    append(&buf, &pos, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const off3 = pos;
    append(&buf, &pos, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 64 64] /Contents 4 0 R >>\nendobj\n");
    const stream = "0 g 10 10 44 44 re f\n";
    const off4 = pos;
    const obj4 = try std.fmt.bufPrint(
        buf[pos..],
        "4 0 obj\n<< /Length {d} >>\nstream\n{s}endstream\nendobj\n",
        .{ stream.len, stream },
    );
    pos += obj4.len;
    const off5 = pos;
    append(&buf, &pos, "5 0 obj\n<< /Title (Spec Guide) /Author (RA8 Team) >>\nendobj\n");
    const xref_off = pos;
    const xref_s = try std.fmt.bufPrint(
        buf[pos..],
        "xref\n0 6\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \ntrailer\n<< /Size 6 /Root 1 0 R /Info 5 0 R >>\nstartxref\n{d}\n%%EOF\n",
        .{ off1, off2, off3, off4, off5, xref_off },
    );
    pos += xref_s.len;
    const pdf_bytes = buf[0..pos];

    var band: [64 * 16]u8 = undefined;
    var work: [64 * 1024]u8 = undefined;
    var renderer = PdfPageRenderer{
        .bufs = .{ .band_scratch = &band, .work_scratch = &work },
    };

    const sum = try renderer.openPdf(pdf_bytes);
    try std.testing.expectEqual(@as(u32, 1), sum.page_count);
    try std.testing.expectEqualStrings("Spec Guide", sum.title());
    try std.testing.expectEqualStrings("RA8 Team", sum.author());
    try std.testing.expectEqual(ActiveDocKind.pdf, renderer.kind);

    var px: [64 * 32]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(64, 64, &px, .gray4);
    try std.testing.expect(renderer.renderPage(0, &surf, surf.bounds()));
    try std.testing.expectEqual(@as(u32, 1), renderer.pages_drawn);
    try std.testing.expectEqual(ui_gfx.Color.fromGray4(0x0), surf.getPixel(32, 32));
    try std.testing.expectEqual(ui_gfx.Color.fromGray4(0xF), surf.getPixel(1, 1));
    try std.testing.expect(!renderer.renderPage(1, &surf, surf.bounds()));

    var z_center = reader_mod.ZoomState{};
    z_center.setScale(200, 64, 64);
    z_center.pan(32, 32, 64, 64);
    var px_zoom: [64 * 32]u8 = @splat(0xFF);
    var surf_zoom = ui_gfx.Surface.init(64, 64, &px_zoom, .gray4);
    try std.testing.expect(renderer.renderPageZoomed(0, z_center, &surf_zoom, surf_zoom.bounds()));
    try std.testing.expect(!std.mem.eql(u8, &px, &px_zoom));
    try std.testing.expectEqual(ui_gfx.Color.fromGray4(0x0), surf_zoom.getPixel(32, 32));
}

test "PdfPageRenderer opens and renders minimal DjVu document via fw_pdf (M5)" {
    var djvu: [4 + 4 + 4 + 4 + 4 + 4 + 10]u8 = @splat(0);
    @memcpy(djvu[0..4], "AT&T");
    @memcpy(djvu[4..8], "FORM");
    std.mem.writeInt(u32, djvu[8..12], 4 + 8 + 10, .big);
    @memcpy(djvu[12..16], "DJVU");
    @memcpy(djvu[16..20], "INFO");
    std.mem.writeInt(u32, djvu[20..24], 10, .big);
    std.mem.writeInt(u16, djvu[24..26], 32, .big);
    std.mem.writeInt(u16, djvu[26..28], 32, .big);
    djvu[28] = 24;
    djvu[29] = 0;
    std.mem.writeInt(u16, djvu[30..32], 300, .little);
    djvu[32] = 22;
    djvu[33] = 1;

    var band: [32 * 16]u8 = undefined;
    var work: [8 * 1024]u8 = undefined;
    var renderer = PdfPageRenderer{
        .bufs = .{ .band_scratch = &band, .work_scratch = &work },
    };

    const sum = try renderer.openDjvu(&djvu);
    try std.testing.expectEqual(@as(u32, 1), sum.page_count);
    try std.testing.expectEqual(ActiveDocKind.djvu, renderer.kind);

    var px: [32 * 16]u8 = @splat(0x00);
    var surf = ui_gfx.Surface.init(32, 32, &px, .gray4);
    try std.testing.expect(renderer.renderPage(0, &surf, surf.bounds()));
    try std.testing.expectEqual(@as(u32, 1), renderer.pages_drawn);
    try std.testing.expectEqual(ui_gfx.Color.fromGray4(0xF), surf.getPixel(16, 16));
    var z_dj = reader_mod.ZoomState{};
    z_dj.setScale(200, 32, 32);
    z_dj.pan(16, 16, 32, 32);
    try std.testing.expect(renderer.renderPageZoomed(0, z_dj, &surf, surf.bounds()));
}

test "PdfPageRenderer lifts 1024-object XRef cap via resident paged fallback" {
    // Build a valid PDF with 1,500 xref entries (exceeds old 1024 cap) in only 64 KiB work scratch!
    const num_objs: usize = 1500;
    const alloc = std.testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(alloc);

    try list.appendSlice(alloc, "%PDF-1.7\n");
    const off1 = list.items.len;
    try list.appendSlice(alloc, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = list.items.len;
    try list.appendSlice(alloc, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const off3 = list.items.len;
    try list.appendSlice(alloc, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 64 64] /Contents 4 0 R >>\nendobj\n");
    const off4 = list.items.len;
    const stm = "0 g 8 8 48 48 re f\n";
    var o4_buf: [128]u8 = undefined;
    try list.appendSlice(alloc, try std.fmt.bufPrint(&o4_buf, "4 0 obj\n<< /Length {d} >>\nstream\n{s}endstream\nendobj\n", .{ stm.len, stm }));
    const xref_off = list.items.len;
    var hdr_buf: [64]u8 = undefined;
    try list.appendSlice(alloc, try std.fmt.bufPrint(&hdr_buf, "xref\n0 {d}\n0000000000 65535 f \n", .{num_objs}));
    var line: [20]u8 = undefined;
    for (1..num_objs) |i| {
        const off: usize = switch (i) {
            1 => off1,
            2 => off2,
            3 => off3,
            4 => off4,
            else => 0,
        };
        const flag: u8 = if (i <= 4) 'n' else 'f';
        const gen: u16 = if (i <= 4) 0 else 65535;
        try list.appendSlice(alloc, try std.fmt.bufPrint(&line, "{d:0>10} {d:0>5} {c} \n", .{ off, gen, flag }));
    }
    var tr_buf: [128]u8 = undefined;
    try list.appendSlice(alloc, try std.fmt.bufPrint(&tr_buf, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ num_objs, xref_off }));

    var band: [64 * 16]u8 = undefined;
    var work: [64 * 1024]u8 = undefined;
    var renderer = PdfPageRenderer{
        .bufs = .{ .band_scratch = &band, .work_scratch = &work },
    };
    const sum = try renderer.openPdfPaged(list.items);
    try std.testing.expectEqual(@as(u32, 1), sum.page_count);
    var px: [64 * 32]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(64, 64, &px, .gray4);
    try std.testing.expect(renderer.renderPage(0, &surf, surf.bounds()));
    try std.testing.expectEqual(ui_gfx.Color.fromGray4(0x0), surf.getPixel(32, 32));

    // Also verify native resident openPdf opens 1,500-object PDF directly when SDRAM work_scratch >= 256 KiB.
    const big_work = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(big_work);
    var renderer_big = PdfPageRenderer{
        .bufs = .{ .band_scratch = &band, .work_scratch = big_work },
    };
    const sum_big = try renderer_big.openPdf(list.items);
    try std.testing.expectEqual(@as(u32, 1), sum_big.page_count);
    try std.testing.expect(!renderer_big.isStreaming());
    try std.testing.expect(renderer_big.renderPage(0, &surf, surf.bounds()));
}

test "PdfPageRenderer wires TOC outlines, auto-crop, 2-column split, reflow mode, and encrypted PDF unlock" {
    // 1. Build a 2-column PDF with wide white margins, TOC outline, and text for reflow.
    var buf: [4096]u8 = undefined;
    var pos: usize = 0;
    const put = struct {
        fn f(dst: []u8, c: *usize, s: []const u8) void {
            @memcpy(dst[c.* .. c.* + s.len], s);
            c.* += s.len;
        }
    }.f;
    put(&buf, &pos, "%PDF-1.7\n");
    const off1 = pos;
    put(&buf, &pos, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R /Outlines 6 0 R >>\nendobj\n");
    const off2 = pos;
    put(&buf, &pos, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const off3 = pos;
    put(&buf, &pos, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 120 120] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>\nendobj\n");
    // Two dark columns with wide 25pt margins and a clean central gutter [50..70], plus extractable text inside columns.
    const stm = "0 g 25 25 25 70 re f 70 25 25 70 re f BT /F1 6 Tf 26 80 Td (Two) Tj 71 80 Td (Col) Tj ET\n";
    const off4 = pos;
    const o4 = try std.fmt.bufPrint(buf[pos..], "4 0 obj\n<< /Length {d} >>\nstream\n{s}endstream\nendobj\n", .{ stm.len, stm });
    pos += o4.len;
    const off5 = pos;
    put(&buf, &pos, "5 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n");
    const off6 = pos;
    put(&buf, &pos, "6 0 obj\n<< /Type /Outlines /First 7 0 R /Last 7 0 R /Count 1 >>\nendobj\n");
    const off7 = pos;
    put(&buf, &pos, "7 0 obj\n<< /Title (Introduction) /Parent 6 0 R /Dest [3 0 R /Fit] >>\nendobj\n");
    const xref_off = pos;
    const xr = try std.fmt.bufPrint(
        buf[pos..],
        "xref\n0 8\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \ntrailer\n<< /Size 8 /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n",
        .{ off1, off2, off3, off4, off5, off6, off7, xref_off },
    );
    pos += xr.len;

    var band: [128 * 32]u8 = undefined;
    var work: [64 * 1024]u8 = undefined;
    var renderer = PdfPageRenderer{
        .bufs = .{ .band_scratch = &band, .work_scratch = &work },
    };
    const sum = try renderer.openPdf(buf[0..pos]);
    try std.testing.expectEqual(@as(u16, 1), sum.toc_count);
    try std.testing.expectEqualStrings("Introduction", renderer.tocSlice()[0].title());

    // Populate ReaderEngine TOC directly.
    var engine = reader_mod.ReaderEngine.init();
    engine.openBook(.{ .book_id = 1, .format = .pdf, .total_pages = 1 }, .{});
    const added = renderer.populateReaderToc(&engine);
    try std.testing.expectEqual(@as(usize, 1), added);
    try std.testing.expectEqualStrings("Introduction", engine.toc[0].title());

    // Auto-crop detects tight ink bounds and eliminates white margins.
    const layout = renderer.detectPageLayout(0).?;
    try std.testing.expect(layout.crop.has_ink);
    try std.testing.expect(layout.article.is_two_column);

    var fb_full: [120 * 60]u8 = @splat(0xFF);
    var surf_full = ui_gfx.Surface.init(120, 120, &fb_full, .gray4);
    try std.testing.expect(renderer.renderPage(0, &surf_full, surf_full.bounds()));

    renderer.setAutoCropMargins(true);
    var fb_crop: [120 * 60]u8 = @splat(0xFF);
    var surf_crop = ui_gfx.Surface.init(120, 120, &fb_crop, .gray4);
    try std.testing.expect(renderer.renderPage(0, &surf_crop, surf_crop.bounds()));
    try std.testing.expect(!std.mem.eql(u8, &fb_full, &fb_crop));

    // 2-column reading mode creates 4 sub-viewports (Left top/bot, Right top/bot) and steps cleanly.
    renderer.setNavMode(.article_2col);
    var fb_c0: [120 * 60]u8 = @splat(0xFF);
    var surf_c0 = ui_gfx.Surface.init(120, 120, &fb_c0, .gray4);
    try std.testing.expect(renderer.renderPage(0, &surf_c0, surf_c0.bounds()));
    try std.testing.expectEqual(@as(u8, 4), renderer.sub_viewport_count);
    const step = renderer.advanceSubViewport(0);
    try std.testing.expect(!step.page_changed and step.sub_viewport == 1);

    // Reflow mode extracts text and renders readable glyphs onto surface.
    renderer.setNavMode(.pdf_reflow);
    var reflow_txt: [256]u8 = undefined;
    const extracted = try renderer.extractPageReflowText(0, &reflow_txt);
    try std.testing.expect(std.mem.indexOf(u8, extracted, "Two") != null);
    try std.testing.expect(std.mem.indexOf(u8, extracted, "Col") != null);
    var fb_reflow: [120 * 60]u8 = @splat(0xFF);
    var surf_reflow = ui_gfx.Surface.init(120, 120, &fb_reflow, .gray4);
    try std.testing.expect(renderer.renderPage(0, &surf_reflow, surf_reflow.bounds()));

    // 2. Encrypted PDF returns honest error.EncryptedPdf, then unlocks via authenticatePdf().
    const file_id = "ABCDEF0123456789";
    const o_val: [32]u8 = @splat(0x33);
    const p_val: i32 = -4;
    var fkey: [5]u8 = undefined;
    fw_pdf.security.deriveFileKeyR2to4("pass123", &o_val, p_val, file_id, 2, 5, true, &fkey);
    var u_val: [32]u8 = undefined;
    fw_pdf.security.rc4Apply(&fkey, &fw_pdf.security.pdf_padding, &u_val);
    const plain_s = "0 g 10 10 44 44 re f\n";
    var okey: [16]u8 = undefined;
    const okey_len = fw_pdf.security.deriveObjectKey(&fkey, 4, 0, false, &okey);
    var enc_s: [plain_s.len]u8 = undefined;
    fw_pdf.security.rc4Apply(okey[0..okey_len], plain_s, &enc_s);

    const hex_chars = "0123456789ABCDEF";
    var o_hex: [64]u8 = undefined;
    var u_hex: [64]u8 = undefined;
    var id_hex: [32]u8 = undefined;
    for (o_val, 0..) |b, i| {
        o_hex[i * 2] = hex_chars[b >> 4];
        o_hex[i * 2 + 1] = hex_chars[b & 0x0F];
    }
    for (u_val, 0..) |b, i| {
        u_hex[i * 2] = hex_chars[b >> 4];
        u_hex[i * 2 + 1] = hex_chars[b & 0x0F];
    }
    for (file_id, 0..) |b, i| {
        id_hex[i * 2] = hex_chars[b >> 4];
        id_hex[i * 2 + 1] = hex_chars[b & 0x0F];
    }

    var ebuf: [2048]u8 = undefined;
    var epos: usize = 0;
    put(&ebuf, &epos, "%PDF-1.4\n");
    const e1 = epos;
    put(&ebuf, &epos, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const e2 = epos;
    put(&ebuf, &epos, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const e3 = epos;
    put(&ebuf, &epos, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 64 64] /Contents 4 0 R >>\nendobj\n");
    const e4 = epos;
    const e4h = try std.fmt.bufPrint(ebuf[epos..], "4 0 obj\n<< /Length {d} >>\nstream\n", .{enc_s.len});
    epos += e4h.len;
    put(&ebuf, &epos, &enc_s);
    put(&ebuf, &epos, "\nendstream\nendobj\n");
    const e5 = epos;
    const e5s = try std.fmt.bufPrint(ebuf[epos..], "5 0 obj\n<< /Filter /Standard /V 1 /R 2 /Length 40 /P {d} /O <{s}> /U <{s}> >>\nendobj\n", .{ p_val, o_hex, u_hex });
    epos += e5s.len;
    const exref = epos;
    const exs = try std.fmt.bufPrint(
        ebuf[epos..],
        "xref\n0 6\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \ntrailer\n<< /Size 6 /Root 1 0 R /Encrypt 5 0 R /ID [<{s}> <{s}>] >>\nstartxref\n{d}\n%%EOF\n",
        .{ e1, e2, e3, e4, e5, id_hex, id_hex, exref },
    );
    epos += exs.len;

    renderer.setNavMode(.full_page);
    renderer.setAutoCropMargins(false);
    try std.testing.expectError(error.EncryptedPdf, renderer.openPdf(ebuf[0..epos]));
    try std.testing.expect(renderer.needsPassword());
    try std.testing.expect(!renderer.isOpen());
    try std.testing.expectError(error.InvalidPassword, renderer.authenticatePdf("nope"));
    const unlocked = try renderer.authenticatePdf("pass123");
    try std.testing.expectEqual(@as(u32, 1), unlocked.page_count);
    try std.testing.expect(unlocked.is_encrypted and !unlocked.needs_password);
    try std.testing.expect(renderer.isOpen());
    var fb_u: [64 * 32]u8 = @splat(0xFF);
    var surf_u = ui_gfx.Surface.init(64, 64, &fb_u, .gray4);
    try std.testing.expect(renderer.renderPage(0, &surf_u, surf_u.bounds()));
    try std.testing.expectEqual(ui_gfx.Color.fromGray4(0x0), surf_u.getPixel(32, 32));
}
