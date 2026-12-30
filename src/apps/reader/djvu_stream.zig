//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming random-access DjVu (`AT&TFORM...DJVU` and bundled
//! multi-page `AT&TFORM...DJVM`) document reader over `BlockReadHook`.
//! Supports >2 MiB files and >64 pages without slurping the file into RAM:
//! open reads only 8-byte IFF chunk headers, fetches single pages on demand
//! into caller scratch, extracts `TXTa` text for reflow, and parses `NAVM` TOC.

const std = @import("std");
const fw_pdf = @import("fw_pdf");
const pdf_xref = @import("pdf_xref.zig");
const pdf_reading = @import("pdf_reading.zig");

pub const PdfError = pdf_xref.PdfError;
pub const BlockReadHook = pdf_xref.BlockReadHook;

pub const max_indexed_pages: usize = 256;

pub const StreamDjvuKind = enum(u8) {
    single_djvu = 0,
    multi_djvm = 1,
};

pub const StreamDjvuPage = struct {
    form_offset: u64 = 0, // offset of "FORM" chunk header in file
    form_len: u32 = 0, // total bytes of "FORM" + size(4) + payload
    width: u16 = 0,
    height: u16 = 0,
};

pub const StreamingDjVuDocument = struct {
    kind: StreamDjvuKind = .single_djvu,
    form_end: u64 = 0,
    page_count: u32 = 0,
    indexed_count: usize = 0,
    pages: [max_indexed_pages]StreamDjvuPage = undefined,
    dirm_bundled: bool = false,
    dirm_page_count: u16 = 0,
    navm_offset: u64 = 0,
    navm_len: u32 = 0,

    /// Opens a single-page or multi-page DjVu over `hook` by reading only IFF
    /// chunk headers (O(pages * 8 B) I/O). Never slurps >2 MiB DjVu payloads.
    pub noinline fn open(hook: BlockReadHook) PdfError!StreamingDjVuDocument {
        if (hook.file_size < 16) return error.InvalidDjVu;
        var hdr: [16]u8 = undefined;
        if (!hook.readExact(0, &hdr)) return error.StreamReadError;
        if (!std.mem.eql(u8, hdr[0..8], "AT&TFORM")) return error.InvalidDjVu;
        const form_size = std.mem.readInt(u32, hdr[8..12], .big);
        const form_end = @as(u64, 12) + form_size;
        if (form_size < 4 or form_end > hook.file_size) return error.InvalidDjVu;

        var doc = StreamingDjVuDocument{ .form_end = form_end };
        const form_tag = hdr[12..16];
        if (std.mem.eql(u8, form_tag, "DJVU")) {
            doc.kind = .single_djvu;
            const dims = probeInfoDims(hook, 16, form_end);
            if (dims.width == 0 or dims.height == 0) return error.InvalidDjVu;
            doc.pages[0] = .{
                .form_offset = 4,
                .form_len = @intCast(form_end - 4),
                .width = dims.width,
                .height = dims.height,
            };
            doc.indexed_count = 1;
            doc.page_count = 1;
            return doc;
        }

        if (!std.mem.eql(u8, form_tag, "DJVM")) return error.InvalidDjVu;
        doc.kind = .multi_djvm;

        var off: u64 = 16;
        while (off + 8 <= form_end) {
            var ch_hdr: [12]u8 = undefined;
            if (!hook.readExact(off, ch_hdr[0..8])) return error.StreamReadError;
            const ch_id = ch_hdr[0..4];
            const ch_len = std.mem.readInt(u32, ch_hdr[4..8], .big);
            const data_off = off + 8;
            if (@as(u64, ch_len) > form_end - data_off) return error.InvalidDjVu;

            if (std.mem.eql(u8, ch_id, "DIRM") and ch_len >= 3) {
                var dirm_hdr: [3]u8 = undefined;
                if (hook.readExact(data_off, &dirm_hdr)) {
                    doc.dirm_bundled = (dirm_hdr[0] & 0x80) != 0;
                    doc.dirm_page_count = std.mem.readInt(u16, dirm_hdr[1..3], .big);
                }
            } else if (std.mem.eql(u8, ch_id, "NAVM") and doc.navm_len == 0 and ch_len > 0) {
                doc.navm_offset = data_off;
                doc.navm_len = ch_len;
            } else if (std.mem.eql(u8, ch_id, "FORM") and ch_len >= 4) {
                var sub_tag: [4]u8 = undefined;
                if (hook.readExact(data_off, &sub_tag) and std.mem.eql(u8, &sub_tag, "DJVU")) {
                    const total_chunk_len: u64 = 8 + @as(u64, ch_len);
                    if (doc.indexed_count < max_indexed_pages and total_chunk_len <= std.math.maxInt(u32)) {
                        const dims = probeInfoDims(hook, data_off + 4, data_off + ch_len);
                        doc.pages[doc.indexed_count] = .{
                            .form_offset = off,
                            .form_len = @intCast(total_chunk_len),
                            .width = dims.width,
                            .height = dims.height,
                        };
                        doc.indexed_count += 1;
                    }
                    doc.page_count += 1;
                }
            }

            var next_off = data_off + ch_len;
            if ((ch_len & 1) != 0 and next_off < form_end) next_off += 1;
            if (next_off <= off) return error.InvalidDjVu;
            off = next_off;
        }

        if (doc.page_count == 0) return error.InvalidDjVu;
        return doc;
    }

    /// Resolves `StreamDjvuPage` metadata for `page_index`, supporting >256 pages
    /// via sequential IFF header seek past the inline index table.
    pub noinline fn locatePage(
        self: *const StreamingDjVuDocument,
        hook: BlockReadHook,
        page_index: u32,
    ) PdfError!StreamDjvuPage {
        if (page_index >= self.page_count) return error.PageOutOfRange;
        if (page_index < self.indexed_count) return self.pages[page_index];

        // Overflow scan starting after the last indexed page.
        var cur_idx: u32 = @intCast(self.indexed_count);
        const last = self.pages[self.indexed_count - 1];
        var off: u64 = last.form_offset + last.form_len;
        if ((last.form_len & 1) != 0 and off < self.form_end) off += 1;

        while (off + 8 <= self.form_end) {
            var ch_hdr: [8]u8 = undefined;
            if (!hook.readExact(off, &ch_hdr)) return error.StreamReadError;
            const ch_len = std.mem.readInt(u32, ch_hdr[4..8], .big);
            const data_off = off + 8;
            if (@as(u64, ch_len) > self.form_end - data_off) return error.InvalidDjVu;
            if (std.mem.eql(u8, ch_hdr[0..4], "FORM") and ch_len >= 4) {
                var sub_tag: [4]u8 = undefined;
                if (hook.readExact(data_off, &sub_tag) and std.mem.eql(u8, &sub_tag, "DJVU")) {
                    if (cur_idx == page_index) {
                        const dims = probeInfoDims(hook, data_off + 4, data_off + ch_len);
                        return .{
                            .form_offset = off,
                            .form_len = @intCast(@min(@as(u64, 8) + ch_len, std.math.maxInt(u32))),
                            .width = dims.width,
                            .height = dims.height,
                        };
                    }
                    cur_idx += 1;
                }
            }
            var next_off = data_off + ch_len;
            if ((ch_len & 1) != 0 and next_off < self.form_end) next_off += 1;
            if (next_off <= off) break;
            off = next_off;
        }
        return error.PageOutOfRange;
    }

    /// Reads ONLY page `page_index`'s `FORM...DJVU` chunk into `out_buf` and prepends
    /// `"AT&T"` so `fw_pdf.DjVuDocument.open` can render it directly in bounded RAM.
    pub noinline fn loadPageSlice(
        self: *const StreamingDjVuDocument,
        hook: BlockReadHook,
        page_index: u32,
        out_buf: []u8,
    ) PdfError![]const u8 {
        const pg = try self.locatePage(hook, page_index);
        const need = std.math.add(usize, 4, pg.form_len) catch return error.BufferTooSmall;
        if (out_buf.len < need) return error.BufferTooSmall;
        @memcpy(out_buf[0..4], "AT&T");
        if (!hook.readExact(pg.form_offset, out_buf[4..need])) return error.StreamReadError;
        return out_buf[0..need];
    }

    /// Extracts uncompressed `TXTa` text layer from `page_index` for reflow mode.
    pub noinline fn extractPageText(
        self: *const StreamingDjVuDocument,
        hook: BlockReadHook,
        page_index: u32,
        out_utf8: []u8,
        page_buf: []u8,
    ) PdfError![]u8 {
        const slice = try self.loadPageSlice(hook, page_index, page_buf);
        const doc = try fw_pdf.DjVuDocument.open(slice);
        const pg = try doc.getPage(0);
        const raw = pg.txta orelse return out_utf8[0..0];
        const take = @min(raw.len, out_utf8.len);
        @memcpy(out_utf8[0..take], raw[0..take]);
        return out_utf8[0..take];
    }

    /// Extracts DjVu `NAVM` outline bookmarks if stored in uncompressed form.
    /// Format (uncompressed NAVM body): u16be count, followed by records:
    ///   u8 child_count, u24be desc_len, desc[desc_len], u24be url_len, url[url_len]
    /// where url is `"#1"`..`"#N"` (1-based page number).
    pub noinline fn extractOutlines(
        self: *const StreamingDjVuDocument,
        hook: BlockReadHook,
        out_items: []pdf_reading.PdfTocEntry,
        scratch: []u8,
    ) usize {
        if (self.navm_len < 2 or out_items.len == 0 or scratch.len < 16) return 0;
        const take = @min(@as(usize, self.navm_len), scratch.len);
        if (!hook.readExact(self.navm_offset, scratch[0..take])) return 0;
        return parseRawNavmOutlines(scratch[0..take], self.page_count, out_items);
    }
};

const PageDims = struct { width: u16 = 0, height: u16 = 0 };

fn probeInfoDims(hook: BlockReadHook, body_start: u64, body_end: u64) PageDims {
    var off = body_start;
    var guard: usize = 0;
    while (off + 8 <= body_end and guard < 16) : (guard += 1) {
        var ch: [8]u8 = undefined;
        if (!hook.readExact(off, &ch)) break;
        const ch_len = std.mem.readInt(u32, ch[4..8], .big);
        const data_off = off + 8;
        if (@as(u64, ch_len) > body_end - data_off) break;
        if (std.mem.eql(u8, ch[0..4], "INFO") and ch_len >= 5) {
            var info: [5]u8 = undefined;
            if (hook.readExact(data_off, &info)) {
                return .{
                    .width = std.mem.readInt(u16, info[0..2], .big),
                    .height = std.mem.readInt(u16, info[2..4], .big),
                };
            }
            break;
        }
        var next_off = data_off + ch_len;
        if ((ch_len & 1) != 0 and next_off < body_end) next_off += 1;
        if (next_off <= off) break;
        off = next_off;
    }
    return .{};
}

fn parseRawNavmOutlines(data: []const u8, page_count: u32, out_items: []pdf_reading.PdfTocEntry) usize {
    if (data.len < 2) return 0;
    const total = std.mem.readInt(u16, data[0..2], .big);
    if (total == 0 or total > 4096) return 0;
    var pos: usize = 2;
    var written: usize = 0;
    var depth_stack: [8]u16 = @splat(0);
    var depth: usize = 0;

    var idx: u16 = 0;
    while (idx < total and pos + 4 <= data.len) : (idx += 1) {
        const n_children = data[pos];
        pos += 1;
        if (pos + 3 > data.len) break;
        const desc_len: usize = (@as(usize, data[pos]) << 16) | (@as(usize, data[pos + 1]) << 8) | data[pos + 2];
        pos += 3;
        if (desc_len > data.len - pos) break;
        const desc = data[pos .. pos + desc_len];
        pos += desc_len;
        if (pos + 3 > data.len) break;
        const url_len: usize = (@as(usize, data[pos]) << 16) | (@as(usize, data[pos + 1]) << 8) | data[pos + 2];
        pos += 3;
        if (url_len > data.len - pos) break;
        const url = data[pos .. pos + url_len];
        pos += url_len;

        var page_idx: u32 = 0;
        if (url.len >= 2 and url[0] == '#') {
            if (std.fmt.parseInt(u32, url[1..], 10)) |one_based| {
                if (one_based > 0) page_idx = @min(one_based - 1, page_count -| 1);
            } else |_| {}
        }
        if (desc.len > 0 and written < out_items.len) {
            out_items[written] = pdf_reading.PdfTocEntry.init(desc, @intCast(@min(depth, 3)), page_idx);
            written += 1;
        }
        if (n_children > 0 and depth + 1 < depth_stack.len) {
            depth_stack[depth] = n_children;
            depth += 1;
        } else {
            while (depth > 0) {
                if (depth_stack[depth - 1] > 1) {
                    depth_stack[depth - 1] -= 1;
                    break;
                }
                depth_stack[depth - 1] = 0;
                depth -= 1;
            }
        }
    }
    return written;
}

test "StreamingDjVuDocument opens >3 MiB 100-page virtual DJVM without slurping and renders pages" {
    // Build one valid 42-byte FORM...DJVU page chunk (INFO 32x32 + TXTa "PageText").
    const PageChunk = struct {
        fn build() [46]u8 {
            var p: [46]u8 = @splat(0);
            @memcpy(p[0..4], "FORM");
            std.mem.writeInt(u32, p[4..8], 38, .big); // 4("DJVU") + 18(INFO) + 16(TXTa)
            @memcpy(p[8..12], "DJVU");
            @memcpy(p[12..16], "INFO");
            std.mem.writeInt(u32, p[16..20], 10, .big);
            std.mem.writeInt(u16, p[20..22], 32, .big);
            std.mem.writeInt(u16, p[22..24], 32, .big);
            p[24] = 24;
            p[25] = 0;
            std.mem.writeInt(u16, p[26..28], 300, .little);
            p[28] = 22;
            p[29] = 1;
            @memcpy(p[30..34], "TXTa");
            std.mem.writeInt(u32, p[34..38], 8, .big);
            @memcpy(p[38..46], "PageText");
            return p;
        }
    };

    const VirtualBigDjvu = struct {
        const page_blob = PageChunk.build();
        const pad_chunk_payload: u32 = 36_000; // 100 * ~36 KiB = ~3.6 MiB total (> 2 MiB!)
        const num_pages: u32 = 100;
        const pad_chunk_total: u64 = 8 + pad_chunk_payload;
        const stride: u64 = pad_chunk_total + page_blob.len;
        const header_len: u64 = 16;
        const total_size: u64 = header_len + @as(u64, num_pages) * stride;

        bytes_read: u64 = 0,

        fn readAt(raw: ?*anyopaque, offset: u64, dst: []u8) usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (offset >= total_size) return 0;
            const take: usize = @intCast(@min(@as(u64, dst.len), total_size - offset));
            var hdr: [16]u8 = undefined;
            @memcpy(hdr[0..8], "AT&TFORM");
            std.mem.writeInt(u32, hdr[8..12], @intCast(total_size - 12), .big);
            @memcpy(hdr[12..16], "DJVM");

            var pad_hdr: [8]u8 = undefined;
            @memcpy(pad_hdr[0..4], "SKIP");
            std.mem.writeInt(u32, pad_hdr[4..8], pad_chunk_payload, .big);

            for (0..take) |i| {
                const pos = offset + i;
                if (pos < header_len) {
                    dst[i] = hdr[@intCast(pos)];
                } else {
                    const rel = (pos - header_len) % stride;
                    if (rel < 8) {
                        dst[i] = pad_hdr[@intCast(rel)];
                    } else if (rel < pad_chunk_total) {
                        dst[i] = 0;
                    } else {
                        dst[i] = page_blob[@intCast(rel - pad_chunk_total)];
                    }
                }
            }
            self.bytes_read += take;
            return take;
        }
    };

    var src = VirtualBigDjvu{};
    const hook = BlockReadHook{
        .ctx = &src,
        .file_size = VirtualBigDjvu.total_size,
        .read_at = VirtualBigDjvu.readAt,
    };
    try std.testing.expect(hook.file_size > 3_500_000);

    const doc = try StreamingDjVuDocument.open(hook);
    try std.testing.expectEqual(@as(u32, 100), doc.page_count);
    // Open scanned only chunk headers (< 8 KiB) instead of slurping >3.5 MiB!
    try std.testing.expect(src.bytes_read < 8 * 1024);

    // Load page 99 (beyond fw_pdf's 64-page cap!) and render via fw_pdf.DjVuDocument.
    var page_buf: [256]u8 = undefined;
    const single = try doc.loadPageSlice(hook, 99, &page_buf);
    const dj = try fw_pdf.DjVuDocument.open(single);
    try std.testing.expectEqual(@as(usize, 1), dj.page_count);

    var txt_out: [64]u8 = undefined;
    const txt = try doc.extractPageText(hook, 99, &txt_out, &page_buf);
    try std.testing.expectEqualStrings("PageText", txt);
}

test "parseRawNavmOutlines extracts nested DjVu TOC bookmarks" {
    var navm: [64]u8 = undefined;
    var p: usize = 0;
    std.mem.writeInt(u16, navm[p..][0..2], 2, .big);
    p += 2;
    // Item 0: 1 child, "Part 1", "#1"
    navm[p] = 1;
    p += 1;
    navm[p] = 0;
    navm[p + 1] = 0;
    navm[p + 2] = 6;
    p += 3;
    @memcpy(navm[p .. p + 6], "Part 1");
    p += 6;
    navm[p] = 0;
    navm[p + 1] = 0;
    navm[p + 2] = 2;
    p += 3;
    @memcpy(navm[p .. p + 2], "#1");
    p += 2;
    // Item 1: 0 children, "Sec 1.1", "#4"
    navm[p] = 0;
    p += 1;
    navm[p] = 0;
    navm[p + 1] = 0;
    navm[p + 2] = 7;
    p += 3;
    @memcpy(navm[p .. p + 7], "Sec 1.1");
    p += 7;
    navm[p] = 0;
    navm[p + 1] = 0;
    navm[p + 2] = 2;
    p += 3;
    @memcpy(navm[p .. p + 2], "#4");
    p += 2;

    var out: [4]pdf_reading.PdfTocEntry = undefined;
    const n = parseRawNavmOutlines(navm[0..p], 10, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("Part 1", out[0].title());
    try std.testing.expectEqual(@as(u8, 0), out[0].depth);
    try std.testing.expectEqual(@as(u32, 0), out[0].page_index);
    try std.testing.expectEqualStrings("Sec 1.1", out[1].title());
    try std.testing.expectEqual(@as(u8, 1), out[1].depth);
    try std.testing.expectEqual(@as(u32, 3), out[1].page_index);
}
