//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding PDF 1.7/2.0 and DjVu page renderer powered by
//! `fw_pdf` (`bsikar/fw-pdf`). Renders pages in bounded-RAM grayscale
//! `BandCanvas` strips using caller-owned SDRAM scratch buffers and blits
//! directly into `ui_gfx.Surface` (`gray4`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_pdf = @import("fw_pdf");
const cbz_pages = @import("cbz_pages.zig");
const reader_mod = @import("reader.zig");
const zoom_blit = @import("zoom_blit.zig");

pub const PdfError = fw_pdf.PdfError;

pub const ActiveDocKind = enum(u8) {
    none = 0,
    pdf = 1,
    djvu = 2,
};

/// Caller-owned SDRAM scratch buffers (must not alias the loaded document bytes).
/// - `band_scratch`: holds one horizontal grayscale strip (`rect.w * band_h` bytes).
/// - `work_scratch`: carved into `[]fw_pdf.XrefEntry`, page content stream buffer,
///   and `fw_pdf` filter/rasterizer working scratch.
pub const PdfRenderBuffers = struct {
    band_scratch: []u8,
    work_scratch: []u8,
    content_scratch: []u8 = &.{},
};

pub const OpenSummary = struct {
    page_count: u32 = 1,
    title_buf: [96]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [64]u8 = @splat(0),
    author_len: u8 = 0,

    pub fn title(self: *const OpenSummary) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const OpenSummary) []const u8 {
        return self.author_buf[0..self.author_len];
    }
};

pub const max_xref_entries: usize = 1024;
const min_content_scratch: usize = 16 * 1024;

pub const PdfPageRenderer = struct {
    kind: ActiveDocKind = .none,
    bufs: ?PdfRenderBuffers = null,
    pdf_doc: ?fw_pdf.Document = null,
    djvu_doc: ?fw_pdf.DjVuDocument = null,
    page_count: u32 = 0,
    xref_bytes_reserved: usize = 0,
    page_cache: ?*cbz_pages.Gray4PageCache = null,
    page_generation: u32 = 1,
    cache_book_tag: u64 = 0x5044_4630,
    pages_drawn: u32 = 0,
    last_error: ?PdfError = null,

    pub fn bumpGeneration(self: *PdfPageRenderer) void {
        self.page_generation +%= 1;
        if (self.page_generation == 0) self.page_generation = 1;
    }

    pub fn close(self: *PdfPageRenderer) void {
        self.kind = .none;
        self.pdf_doc = null;
        self.djvu_doc = null;
        self.page_count = 0;
        self.xref_bytes_reserved = 0;
        self.last_error = null;
        self.bumpGeneration();
    }

    pub fn isOpen(self: *const PdfPageRenderer) bool {
        return self.kind != .none and self.page_count > 0;
    }

    /// Opens a resident PDF byte slice using caller-owned `bufs.work_scratch`.
    pub noinline fn openPdf(self: *PdfPageRenderer, data: []const u8) PdfError!OpenSummary {
        self.close();
        const bufs = self.bufs orelse return error.BufferTooSmall;
        const carved = carveXrefAndWork(bufs.work_scratch) orelse return error.BufferTooSmall;

        const doc = try fw_pdf.Document.open(data, carved.xref, carved.work);
        const total = try fw_pdf.pages.countPages(&doc, carved.work);
        if (total == 0) return error.PageOutOfRange;

        var summary = OpenSummary{ .page_count = total };
        if (fw_pdf.pages.extractMetadata(&doc, carved.work)) |meta| {
            summary.title_len = ui_gfx.copyUtf8Trunc(&summary.title_buf, meta.title.slice());
            summary.author_len = ui_gfx.copyUtf8Trunc(&summary.author_buf, meta.author.slice());
        } else |_| {}

        self.kind = .pdf;
        self.pdf_doc = doc;
        self.page_count = total;
        self.xref_bytes_reserved = carved.reserved_bytes;
        self.last_error = null;
        return summary;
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

    /// Renders `page_index` at 100% zoom into `rect` on `surf`.
    pub noinline fn renderPage(
        self: *PdfPageRenderer,
        page_index: u32,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        return self.renderPageZoomed(page_index, .{}, surf, rect);
    }

    /// Renders `page_index` into `rect` on `surf` with real zoom & pan (vector re-rasterization for PDF, scaled band crop for DjVu).
    pub noinline fn renderPageZoomed(
        self: *PdfPageRenderer,
        page_index: u32,
        zoom: reader_mod.ZoomState,
        surf: *ui_gfx.Surface,
        rect: ui_gfx.Rect,
    ) bool {
        if (self.kind == .none or page_index >= self.page_count) return false;
        if (rect.w == 0 or rect.h == 0) return false;
        const doc_tag = self.cache_book_tag ^ (@as(u64, @backingInt(self.kind)) << 48) ^ self.page_count ^ zoom_blit.zoomCacheTag(zoom);
        if (self.page_cache) |cache| {
            if (cache.lookup(doc_tag, page_index, self.page_generation, rect.w, rect.h)) |cached_px| {
                if (cbz_pages.Gray4PageCache.blitToSurface(cached_px, rect.w, rect.h, surf, rect)) {
                    self.last_error = null;
                    self.pages_drawn +|= 1;
                    return true;
                }
            }
        }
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
                const doc = if (self.pdf_doc) |*d| d else return false;
                if (self.xref_bytes_reserved > bufs.work_scratch.len) return false;
                const rem_work = bufs.work_scratch[self.xref_bytes_reserved..];
                const split = splitContentAndWork(bufs.content_scratch, rem_work) orelse {
                    self.last_error = error.BufferTooSmall;
                    return false;
                };
                var page = fw_pdf.pages.getPage(doc, page_index, split.work) catch |err| {
                    self.last_error = err;
                    return false;
                };
                if (zoom.isZoomed()) {
                    page.crop_box = zoom_blit.computePdfZoomedCropBox(page.crop_box, page.rotate, zoom, rect.w, rect.h);
                }

                var band_y: u32 = 0;
                while (band_y < dst_h) {
                    const cur_h: u32 = @min(max_band_h, dst_h - band_y);
                    var canvas = fw_pdf.BandCanvas.init(bufs.band_scratch, dst_w, band_y, cur_h, dst_h) catch |err| {
                        self.last_error = err;
                        return false;
                    };
                    fw_pdf.renderPageBand(doc, page, &canvas, split.content, split.work) catch |err| {
                        self.last_error = err;
                        return false;
                    };
                    blitBandToSurface(&canvas, surf, rect);
                    band_y += cur_h;
                }
            },
            .djvu => {
                const doc = if (self.djvu_doc) |*d| d else return false;
                const scale_pct: u32 = std.math.clamp(@as(u32, zoom.scale_pct), reader_mod.min_zoom_pct, reader_mod.max_zoom_pct);
                const scaled_w: u32 = @max((dst_w * scale_pct) / 100, dst_w);
                const scaled_h: u32 = @max((dst_h * scale_pct) / 100, dst_h);
                if (zoom.isZoomed() and bufs.band_scratch.len >= scaled_w) {
                    const z_band_h: u32 = @intCast(@min(@as(usize, dst_h), bufs.band_scratch.len / @as(usize, scaled_w)));
                    const max_px: u32 = scaled_w -| dst_w;
                    const max_py: u32 = scaled_h -| dst_h;
                    const px: u32 = @min(@as(u32, @intCast(@max(zoom.pan_x, 0))), max_px);
                    const py: u32 = @min(@as(u32, @intCast(@max(zoom.pan_y, 0))), max_py);
                    var band_y: u32 = 0;
                    while (band_y < dst_h) {
                        const cur_h: u32 = @min(z_band_h, dst_h - band_y);
                        var canvas = fw_pdf.BandCanvas.init(bufs.band_scratch, scaled_w, py + band_y, cur_h, scaled_h) catch |err| {
                            self.last_error = err;
                            return false;
                        };
                        doc.renderPageBand(page_index, &canvas, bufs.work_scratch) catch |err| {
                            self.last_error = err;
                            return false;
                        };
                        blitBandCroppedToSurface(&canvas, px, band_y, surf, rect);
                        band_y += cur_h;
                    }
                } else {
                    var band_y: u32 = 0;
                    while (band_y < dst_h) {
                        const cur_h: u32 = @min(max_band_h, dst_h - band_y);
                        var canvas = fw_pdf.BandCanvas.init(bufs.band_scratch, dst_w, band_y, cur_h, dst_h) catch |err| {
                            self.last_error = err;
                            return false;
                        };
                        doc.renderPageBand(page_index, &canvas, bufs.work_scratch) catch |err| {
                            self.last_error = err;
                            return false;
                        };
                        blitBandToSurface(&canvas, surf, rect);
                        band_y += cur_h;
                    }
                }
            },
        }

        if (self.page_cache) |cache| {
            const needed = ui_gfx.Surface.bytesPerRow(rect.w, .gray4) * @as(usize, rect.h);
            if (cache.allocSlot(doc_tag, page_index, self.page_generation, rect.w, rect.h, needed)) |dst| {
                _ = cbz_pages.Gray4PageCache.captureFromSurface(surf, rect, dst);
            }
        }
        self.last_error = null;
        self.pages_drawn +|= 1;
        return true;
    }

    /// Speculatively render page `page_index` (e.g. N+1 or N-1) into the SDRAM `Gray4PageCache`.
    pub noinline fn prefetchPage(self: *PdfPageRenderer, page_index: u32, width: u16, height: u16) bool {
        const cache = self.page_cache orelse return false;
        if (!cache.isAttached() or self.kind == .none or page_index >= self.page_count or width == 0 or height == 0) return false;
        const doc_tag = self.cache_book_tag ^ (@as(u64, @backingInt(self.kind)) << 48) ^ self.page_count ^ zoom_blit.zoomCacheTag(.{});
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
};

const CarvedXref = struct {
    xref: []fw_pdf.XrefEntry,
    work: []u8,
    reserved_bytes: usize,
};

fn carveXrefAndWork(work_scratch: []u8) ?CarvedXref {
    const align_n: usize = @alignOf(fw_pdf.XrefEntry);
    const entry_sz: usize = @sizeOf(fw_pdf.XrefEntry);
    const base_addr: usize = @intFromPtr(work_scratch.ptr);
    const aligned_addr: usize = std.mem.alignForward(usize, base_addr, align_n);
    const pad: usize = aligned_addr - base_addr;
    if (pad >= work_scratch.len) return null;
    const avail: usize = work_scratch.len - pad;
    const max_possible: usize = avail / entry_sz;
    if (max_possible < 16) return null;
    // Cap xref table to at most 1/4 of scratch (and <= max_xref_entries) so plenty remains for work.
    var count: usize = (avail / 4) / entry_sz;
    if (count < 16) count = 16;
    if (count > max_possible) count = max_possible;
    if (count > max_xref_entries) count = max_xref_entries;
    const xref_bytes = std.math.mul(usize, count, entry_sz) catch return null;
    const reserved = std.math.add(usize, pad, xref_bytes) catch return null;
    if (reserved >= work_scratch.len) return null;
    const xref_ptr: [*]fw_pdf.XrefEntry = @ptrFromInt(aligned_addr);
    return .{
        .xref = xref_ptr[0..count],
        .work = work_scratch[reserved..],
        .reserved_bytes = reserved,
    };
}

const SplitWork = struct {
    content: []u8,
    work: []u8,
};

fn splitContentAndWork(explicit_content: []u8, rem_work: []u8) ?SplitWork {
    if (explicit_content.len >= 4096 and rem_work.len >= 4096) {
        return .{ .content = explicit_content, .work = rem_work };
    }
    if (rem_work.len < 8192) return null;
    const c_len = @min(rem_work.len / 2, @max(min_content_scratch, rem_work.len / 3));
    return .{
        .content = rem_work[0..c_len],
        .work = rem_work[c_len..],
    };
}

fn blitBandCroppedToSurface(canvas: *const fw_pdf.BandCanvas, src_x0: u32, dst_y0: u32, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) void {
    const w: usize = @min(@as(usize, rect.w), @as(usize, canvas.width -| src_x0));
    const h: usize = @min(@as(usize, canvas.band_height), @as(usize, rect.h -| @as(u16, @intCast(@min(dst_y0, rect.h)))));
    if (w == 0 or h == 0) return;
    for (0..h) |dy| {
        const py: u16 = rect.y +| @as(u16, @intCast(dst_y0 + dy));
        const row = canvas.pixels[dy * canvas.width + src_x0 ..];
        for (0..w) |dx| {
            const px: u16 = rect.x +| @as(u16, @intCast(dx));
            const g4 = ui_gfx.bayerGray4(px, py, row[dx]);
            surf.setPixel(px, py, ui_gfx.Color.fromGray4(g4));
        }
    }
}

fn blitBandToSurface(canvas: *const fw_pdf.BandCanvas, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) void {
    if (surf.format == .gray4 and surf.pixels != null) {
        const fb = surf.pixels.?;
        const gx0: usize = @as(usize, surf.clip.x) + rect.x;
        const gy_base: usize = @as(usize, surf.clip.y) + rect.y;
        const max_w: usize = if (gx0 < surf.fb_w and rect.x < surf.clip.w)
            @min(@as(usize, canvas.width), @min(surf.fb_w - gx0, @as(usize, surf.clip.w) - rect.x))
        else
            0;
        if (max_w == 0) return;

        var ly: u32 = 0;
        var drew_h: u16 = 0;
        while (ly < canvas.band_height) : (ly += 1) {
            const py = canvas.band_y + ly;
            if (py >= canvas.page_height) break;
            const dst_y: u32 = @as(u32, rect.y) + py;
            if (dst_y >= surf.clip.h) break;
            const gy: usize = gy_base + py;
            if (gy >= surf.fb_h) break;

            const src_row = canvas.pixels[@as(usize, ly) * @as(usize, canvas.width) ..][0..max_w];
            const dst_row = fb[gy * surf.stride_bytes ..];
            var lx: usize = 0;

            if ((gx0 & 1) == 0) {
                var bi: usize = gx0 >> 1;
                while (lx + 1 < max_w) : (lx += 2) {
                    dst_row[bi] = (src_row[lx] & 0xF0) | (src_row[lx + 1] >> 4);
                    bi += 1;
                }
                if (lx < max_w) {
                    dst_row[bi] = (dst_row[bi] & 0x0F) | (src_row[lx] & 0xF0);
                }
            } else {
                const g0: u8 = src_row[0] >> 4;
                dst_row[gx0 >> 1] = (dst_row[gx0 >> 1] & 0xF0) | g0;
                lx = 1;
                var bi: usize = (gx0 + 1) >> 1;
                while (lx + 1 < max_w) : (lx += 2) {
                    dst_row[bi] = (src_row[lx] & 0xF0) | (src_row[lx + 1] >> 4);
                    bi += 1;
                }
                if (lx < max_w) {
                    dst_row[bi] = (dst_row[bi] & 0x0F) | (src_row[lx] & 0xF0);
                }
            }
            drew_h += 1;
        }
        if (drew_h > 0) {
            surf.markDirtyLocal(.{
                .x = rect.x,
                .y = rect.y + @as(u16, @intCast(canvas.band_y)),
                .w = @intCast(max_w),
                .h = drew_h,
            });
        }
        return;
    }

    var ly: u32 = 0;
    while (ly < canvas.band_height) : (ly += 1) {
        const py = canvas.band_y + ly;
        if (py >= canvas.page_height) break;
        const dst_y: u32 = @as(u32, rect.y) + py;
        if (dst_y >= surf.clip.h) break;
        const row = canvas.pixels[@as(usize, ly) * @as(usize, canvas.width) ..][0..canvas.width];
        var lx: u32 = 0;
        while (lx < canvas.width) : (lx += 1) {
            const dst_x: u32 = @as(u32, rect.x) + lx;
            if (dst_x >= surf.clip.w) break;
            const g4: u4 = @intCast(row[lx] >> 4);
            surf.setPixel(@intCast(dst_x), @intCast(dst_y), ui_gfx.Color.fromGray4(g4));
        }
    }
}

test "PdfPageRenderer opens and renders real PDF 1.7 document into ui_gfx.Surface via fw_pdf (M5)" {
    // Construct a minimal valid PDF 1.7 with 1 page drawing a black filled rectangle.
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
    // Center of the filled black rectangle must have darkened pixels; corner stays white.
    try std.testing.expectEqual(ui_gfx.Color.fromGray4(0x0), surf.getPixel(32, 32));
    try std.testing.expectEqual(ui_gfx.Color.fromGray4(0xF), surf.getPixel(1, 1));
    try std.testing.expect(!renderer.renderPage(1, &surf, surf.bounds()));

    // RA8FW-2413: Zoomed 200% PDF re-rasterization centered on the black rect darkens outer pixels.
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
    // Build a valid single-page AT&TFORM DJVU with a 10-byte INFO chunk (32x32, 300 dpi).
    var djvu: [4 + 4 + 4 + 4 + 4 + 4 + 10]u8 = @splat(0);
    @memcpy(djvu[0..4], "AT&T");
    @memcpy(djvu[4..8], "FORM");
    std.mem.writeInt(u32, djvu[8..12], 4 + 8 + 10, .big); // "DJVU" + INFO chunk
    @memcpy(djvu[12..16], "DJVU");
    @memcpy(djvu[16..20], "INFO");
    std.mem.writeInt(u32, djvu[20..24], 10, .big);
    std.mem.writeInt(u16, djvu[24..26], 32, .big); // width
    std.mem.writeInt(u16, djvu[26..28], 32, .big); // height
    djvu[28] = 24; // minor version
    djvu[29] = 0; // major version
    std.mem.writeInt(u16, djvu[30..32], 300, .little); // dpi
    djvu[32] = 22; // gamma * 10
    djvu[33] = 1; // flags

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
