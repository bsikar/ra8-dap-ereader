//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming random-access PDF document (`StreamingPdfDocument`) over
//! `BlockReadHook` + `PagedXrefIndex`.
//! Supports >2 MiB PDFs and >65,536-object tables without slurping the file:
//! - Explicit `/Encrypt` detection returning `error.EncryptedPdf` + password unlock
//! - Streaming page-tree counting, `/Info` metadata, and `/Outlines` TOC extraction
//! - Bounded-RAM single-page mini-PDF materialization (with on-the-fly stream
//!   decryption) so `fw_pdf` renders, auto-crops, and reflows any page of a
//!   multi-tens-of-MiB PDF inside tiny SDRAM scratch.

const std = @import("std");
const fw_pdf = @import("fw_pdf");
const pdf_xref = @import("pdf_xref.zig");
const pdf_reading = @import("pdf_reading.zig");
const aux = @import("pdf_stream_aux.zig");

pub const PdfError = pdf_xref.PdfError;
pub const BlockReadHook = pdf_xref.BlockReadHook;

const max_closure_objs: usize = aux.max_closure_objs;
const max_tree_depth: u8 = 32;

pub const RawObject = struct {
    obj_num: u32,
    gen: u16,
    bytes: []const u8,
};

const InheritedPageProps = struct {
    media_box: ?fw_pdf.Rect = null,
    crop_box: ?fw_pdf.Rect = null,
    rotate: ?i32 = null,
    resources_buf: [512]u8 = @splat(0),
    resources_len: usize = 0,

    fn setResources(self: *InheritedPageProps, val_bytes: []const u8) void {
        const take = @min(val_bytes.len, self.resources_buf.len);
        @memcpy(self.resources_buf[0..take], val_bytes[0..take]);
        self.resources_len = take;
    }

    fn resourcesSlice(self: *const InheritedPageProps) ?[]const u8 {
        if (self.resources_len == 0) return null;
        return self.resources_buf[0..self.resources_len];
    }
};

const LocatedPage = struct {
    ref: fw_pdf.lexer.ObjRef,
    props: InheritedPageProps,
    contents_buf: [512]u8 = @splat(0),
    contents_len: usize = 0,
};

pub const StreamingPdfDocument = struct {
    xref: pdf_xref.PagedXrefIndex = .{},
    sec: ?fw_pdf.security.SecurityHandler = null,
    encryption_status: pdf_reading.EncryptionStatus = .none,
    page_count: u32 = 0,
    metadata: fw_pdf.Metadata = .{},

    pub fn isEncrypted(self: *const StreamingPdfDocument) bool {
        return self.xref.has_encrypt or self.sec != null;
    }

    pub fn isAuthenticated(self: *const StreamingPdfDocument) bool {
        if (self.sec) |h| return h.authenticated;
        return !self.xref.has_encrypt;
    }

    /// Opens a PDF over `hook` without slurping the file. If `/Encrypt` requires
    /// a user password or uses an unsupported handler, `self` retains the parsed
    /// XRef/security state and returns `error.EncryptedPdf` so the caller can
    /// inspect `encryption_status` and call `authenticate()`.
    pub noinline fn open(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        scratch: []u8,
    ) PdfError!void {
        self.* = .{};
        self.xref = try pdf_xref.PagedXrefIndex.open(hook, scratch);

        if (self.xref.has_encrypt) {
            try self.initEncryption(hook, scratch);
            if (!self.isAuthenticated()) {
                return error.EncryptedPdf;
            }
        }

        try self.finalizeOpenMetadata(hook, scratch);
    }

    /// Authenticates a password-protected streaming PDF and populates page count
    /// and metadata on success.
    pub noinline fn authenticate(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        password: []const u8,
        scratch: []u8,
    ) PdfError!void {
        if (self.sec) |*handler| {
            try handler.authenticateUser(password);
            self.encryption_status = .unlocked_user_password;
            try self.finalizeOpenMetadata(hook, scratch);
            return;
        }
        if (self.xref.has_encrypt) return error.EncryptedPdf;
    }

    fn initEncryption(self: *StreamingPdfDocument, hook: BlockReadHook, scratch: []u8) PdfError!void {
        var enc_dict_slice: ?[]const u8 = self.xref.encryptDictSlice();
        var obj_buf: [2048]u8 = undefined;
        if (enc_dict_slice == null) {
            if (self.xref.encrypt_ref) |eref| {
                const raw = self.readObjectBytes(hook, eref.num, &obj_buf, scratch) catch {
                    self.encryption_status = .unsupported_encryption;
                    return error.EncryptedPdf;
                };
                const parsed = fw_pdf.lexer.parseIndirectObject(raw.bytes, 0) catch {
                    self.encryption_status = .unsupported_encryption;
                    return error.EncryptedPdf;
                };
                enc_dict_slice = parsed.value.asDict();
            }
        }
        const ed = enc_dict_slice orelse {
            self.encryption_status = .unsupported_encryption;
            return error.EncryptedPdf;
        };
        var handler = fw_pdf.security.SecurityHandler.parseEncryptDict(ed, self.xref.fileIdSlice()) catch {
            self.encryption_status = .unsupported_encryption;
            return error.EncryptedPdf;
        };
        if (handler.authenticateUser("")) |_| {
            self.sec = handler;
            self.encryption_status = .unlocked_empty_password;
        } else |err| {
            self.sec = handler;
            if (err == error.InvalidPassword) {
                self.encryption_status = .password_required;
            } else {
                self.encryption_status = .unsupported_encryption;
            }
            return error.EncryptedPdf;
        }
    }

    fn finalizeOpenMetadata(self: *StreamingPdfDocument, hook: BlockReadHook, scratch: []u8) PdfError!void {
        self.page_count = try self.countPages(hook, scratch);
        if (self.page_count == 0) return error.PageOutOfRange;
        self.metadata = self.extractInfoMetadata(hook, scratch);
    }

    /// Reads one indirect object (`N G obj ... endobj`) from `hook` into `out_buf`.
    /// Handles both `.in_use` direct objects (honoring `/Length` for streams) and
    /// `.compressed` objects inside `ObjStm`.
    pub noinline fn readObjectBytes(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        obj_num: u32,
        out_buf: []u8,
        scratch: []u8,
    ) PdfError!RawObject {
        return self.readObjectInner(hook, obj_num, out_buf, scratch, 0);
    }

    fn readObjectInner(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        obj_num: u32,
        out_buf: []u8,
        scratch: []u8,
        depth: u8,
    ) PdfError!RawObject {
        if (depth >= 8) return error.CycleDetected;
        const entry = (try self.xref.findEntry(hook, obj_num, scratch)) orelse return error.ObjectNotFound;
        switch (entry.kind) {
            .free => return error.ObjectNotFound,
            .in_use => {
                return self.readDirectObject(hook, obj_num, entry.gen_or_index, entry.offset_or_stm, out_buf, scratch, depth);
            },
            .compressed => {
                const stm_num = std.math.cast(u32, entry.offset_or_stm) orelse return error.InvalidXref;
                if (stm_num == obj_num) return error.CycleDetected;
                return self.readCompressedObject(hook, obj_num, stm_num, entry.gen_or_index, out_buf, scratch, depth + 1);
            },
        }
    }

    fn readDirectObject(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        obj_num: u32,
        gen: u16,
        offset: u64,
        out_buf: []u8,
        scratch: []u8,
        depth: u8,
    ) PdfError!RawObject {
        if (offset >= hook.file_size) return error.InvalidXref;
        if (out_buf.len < 64) return error.BufferTooSmall;

        const init_cap = @min(out_buf.len, 2048);
        var loaded = hook.readAt(offset, out_buf[0..init_cap]);
        if (loaded == 0) return error.StreamReadError;

        // Parse header `<num> <gen> obj` and check if it is a dictionary + stream.
        var lex = fw_pdf.lexer.Lexer.init(out_buf[0..loaded]);
        _ = lex.nextToken() catch {};
        _ = lex.nextToken() catch {};
        _ = lex.nextToken() catch {};
        const val_start = lex.pos;

        // Grow buffer if dict header wasn't fully loaded yet.
        while (true) {
            var vlex = fw_pdf.lexer.Lexer.initAt(out_buf[0..loaded], val_start);
            if (vlex.parseValue(0)) |val| {
                vlex.skipWhitespaceAndComments();
                const after_val = vlex.pos;
                if (val == .dict) {
                    // Ensure at least 16 bytes after dict to check for `stream` keyword.
                    if (after_val + 16 > loaded and loaded < out_buf.len and offset + loaded < hook.file_size) {
                        const more = hook.readAt(offset + loaded, out_buf[loaded..@min(out_buf.len, loaded + 2048)]);
                        if (more > 0) {
                            loaded += more;
                            continue;
                        }
                    }
                    if (after_val + 6 <= loaded and std.mem.eql(u8, out_buf[after_val .. after_val + 6], "stream")) {
                        var s_start = after_val + 6;
                        if (s_start < loaded and out_buf[s_start] == '\r') s_start += 1;
                        if (s_start < loaded and out_buf[s_start] == '\n') s_start += 1;

                        const stm_len = try self.resolveStreamLength(hook, val.dict, scratch, depth + 1);
                        const end_est = std.math.add(usize, s_start, stm_len) catch return error.BufferTooSmall;
                        const need = std.math.add(usize, end_est, 48) catch return error.BufferTooSmall;
                        if (need > out_buf.len) return error.BufferTooSmall;
                        const target_total = @min(need, @as(usize, @intCast(@min(@as(u64, out_buf.len), hook.file_size - offset))));
                        if (target_total > loaded) {
                            if (!hook.readExact(offset + loaded, out_buf[loaded..target_total])) return error.StreamReadError;
                            loaded = target_total;
                        }
                        if (std.mem.indexOfPos(u8, out_buf[0..loaded], end_est, "endobj")) |eo| {
                            return .{ .obj_num = obj_num, .gen = gen, .bytes = out_buf[0 .. eo + 6] };
                        }
                        return .{ .obj_num = obj_num, .gen = gen, .bytes = out_buf[0..loaded] };
                    }
                }
                if (std.mem.indexOfPos(u8, out_buf[0..loaded], after_val, "endobj")) |eo| {
                    return .{ .obj_num = obj_num, .gen = gen, .bytes = out_buf[0 .. eo + 6] };
                }
                // Pull one more small chunk if `endobj` sits right past the boundary.
                if (loaded < out_buf.len and offset + loaded < hook.file_size) {
                    const more = hook.readAt(offset + loaded, out_buf[loaded..@min(out_buf.len, loaded + 256)]);
                    if (more > 0) {
                        loaded += more;
                        if (std.mem.indexOfPos(u8, out_buf[0..loaded], after_val, "endobj")) |eo| {
                            return .{ .obj_num = obj_num, .gen = gen, .bytes = out_buf[0 .. eo + 6] };
                        }
                    }
                }
                return .{ .obj_num = obj_num, .gen = gen, .bytes = out_buf[0..loaded] };
            } else |_| {
                if (loaded >= out_buf.len or offset + loaded >= hook.file_size) return error.BufferTooSmall;
                const step = @min(out_buf.len - loaded, 2048);
                const more = hook.readAt(offset + loaded, out_buf[loaded .. loaded + step]);
                if (more == 0) return error.UnexpectedEof;
                loaded += more;
            }
        }
    }

    fn resolveStreamLength(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        dict_bytes: []const u8,
        scratch: []u8,
        depth: u8,
    ) PdfError!usize {
        const lv = (try fw_pdf.lexer.dictLookup(dict_bytes, "Length")) orelse return error.InvalidSyntax;
        if (lv.asU32()) |n| return n;
        if (lv.asRef()) |r| {
            var tmp: [256]u8 = undefined;
            const raw = try self.readObjectInner(hook, r.num, &tmp, scratch, depth);
            const obj = try fw_pdf.lexer.parseIndirectObject(raw.bytes, 0);
            return obj.value.asU32() orelse error.InvalidSyntax;
        }
        return error.InvalidSyntax;
    }

    fn readCompressedObject(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        obj_num: u32,
        stm_num: u32,
        index: u16,
        out_buf: []u8,
        scratch: []u8,
        depth: u8,
    ) PdfError!RawObject {
        if (scratch.len < 1024) return error.BufferTooSmall;
        const raw_cap = scratch.len / 3;
        const raw_stm = try self.readObjectInner(hook, stm_num, scratch[0..raw_cap], scratch[raw_cap..], depth);
        const parsed = try fw_pdf.lexer.parseIndirectObject(raw_stm.bytes, 0);
        const stm = switch (parsed.value) {
            .stream => |s| s,
            else => return error.InvalidXref,
        };
        const n_objs = ((try fw_pdf.lexer.dictLookup(stm.dict_bytes, "N")) orelse return error.InvalidXref).asU32() orelse return error.InvalidXref;
        const first_off = ((try fw_pdf.lexer.dictLookup(stm.dict_bytes, "First")) orelse return error.InvalidXref).asU32() orelse return error.InvalidXref;
        if (index >= n_objs) return error.ObjectNotFound;

        const rem = scratch[raw_cap..];
        const half = rem.len / 2;
        const dec_bytes = try self.decodeStream(stm, stm_num, 0, rem[0..half], rem[half..]);
        if (first_off > dec_bytes.len) return error.CorruptStream;

        var hdr_lex = fw_pdf.lexer.Lexer.init(dec_bytes[0..first_off]);
        var target_rel: usize = 0;
        var next_rel: usize = dec_bytes.len - first_off;
        var i: u32 = 0;
        while (i < n_objs) : (i += 1) {
            _ = try hdr_lex.nextToken();
            const off_tok = try hdr_lex.nextToken();
            const rel: usize = switch (off_tok) {
                .integer => |o| if (o >= 0 and o < dec_bytes.len) @intCast(o) else return error.CorruptStream,
                else => return error.CorruptStream,
            };
            if (i == index) target_rel = rel;
            if (i == index + 1) {
                next_rel = rel;
                break;
            }
        }
        const abs_start = std.math.add(usize, first_off, target_rel) catch return error.CorruptStream;
        const abs_end = @min(dec_bytes.len, std.math.add(usize, first_off, next_rel) catch dec_bytes.len);
        if (abs_start >= abs_end) return error.CorruptStream;

        var wpos: usize = 0;
        try aux.appendUint(out_buf, &wpos, obj_num);
        try aux.appendBytes(out_buf, &wpos, " 0 obj\n");
        try aux.appendBytes(out_buf, &wpos, dec_bytes[abs_start..abs_end]);
        try aux.appendBytes(out_buf, &wpos, "\nendobj\n");
        return .{ .obj_num = obj_num, .gen = 0, .bytes = out_buf[0..wpos] };
    }

    fn decodeStream(
        self: *const StreamingPdfDocument,
        stm: fw_pdf.lexer.StreamVal,
        obj_num: u32,
        gen: u16,
        out: []u8,
        work_in: []u8,
    ) PdfError![]u8 {
        var input: []const u8 = stm.raw_data;
        var work = work_in;
        if (self.sec) |*handler| {
            const min_work = std.math.add(usize, stm.raw_data.len, 64) catch return error.BufferTooSmall;
            if (work.len < min_work) return error.BufferTooSmall;
            const dec_cap = @min(work.len - 64, stm.raw_data.len + 32);
            input = try handler.decryptStream(obj_num, gen, stm.raw_data, work[0..dec_cap]);
            work = work[dec_cap..];
        }
        return fw_pdf.filters.decodeStreamChain(input, stm.dict_bytes, out, work);
    }

    fn decodePdfStringField(
        self: *const StreamingPdfDocument,
        sv: fw_pdf.lexer.StringVal,
        ref: fw_pdf.lexer.ObjRef,
        out: []u8,
    ) []const u8 {
        var raw_buf: [256]u8 = undefined;
        var dec_buf: [256]u8 = undefined;
        const raw = sv.decode(&raw_buf) catch return &.{};
        const plain = if (self.sec) |*h|
            (h.decryptString(ref.num, ref.gen, raw, &dec_buf) catch return &.{})
        else
            raw;
        return fw_pdf.pages.decodePdfTextString(plain, out) catch &.{};
    }

    fn getPagesRootRef(self: *StreamingPdfDocument, hook: BlockReadHook, scratch: []u8) PdfError!fw_pdf.lexer.ObjRef {
        const root_ref = self.xref.root_ref orelse return error.InvalidPageTree;
        var buf: [2048]u8 = undefined;
        const raw = try self.readObjectBytes(hook, root_ref.num, &buf, scratch);
        const obj = try fw_pdf.lexer.parseIndirectObject(raw.bytes, 0);
        const dict = obj.value.asDict() orelse return error.InvalidPageTree;
        const pv = (try fw_pdf.lexer.dictLookup(dict, "Pages")) orelse return error.InvalidPageTree;
        return pv.asRef() orelse return error.InvalidPageTree;
    }

    fn countPages(self: *StreamingPdfDocument, hook: BlockReadHook, scratch: []u8) PdfError!u32 {
        const pages_ref = try self.getPagesRootRef(hook, scratch);
        var buf: [4096]u8 = undefined;
        const raw = try self.readObjectBytes(hook, pages_ref.num, &buf, scratch);
        const obj = try fw_pdf.lexer.parseIndirectObject(raw.bytes, 0);
        const dict = obj.value.asDict() orelse return error.InvalidPageTree;
        const tv = (try fw_pdf.lexer.dictLookup(dict, "Type")) orelse return error.InvalidPageTree;
        const tn = tv.asName() orelse return error.InvalidPageTree;
        if (!fw_pdf.lexer.nameEql(tn, "Pages")) return error.InvalidPageTree;
        if (try fw_pdf.lexer.dictLookup(dict, "Count")) |cv| {
            if (cv.asU32()) |cnt| {
                if (cnt > 0) return cnt;
            }
        }
        // Fallback: count leaf pages directly via kids traversal.
        var counted: u32 = 0;
        var visited: [128]u32 = undefined;
        var vis_len: usize = 0;
        try self.walkCount(hook, pages_ref, &counted, &visited, &vis_len, 0, scratch);
        return counted;
    }

    fn walkCount(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        ref: fw_pdf.lexer.ObjRef,
        counted: *u32,
        visited: *[128]u32,
        vis_len: *usize,
        depth: u8,
        scratch: []u8,
    ) PdfError!void {
        if (depth >= max_tree_depth) return error.DepthExceeded;
        for (visited[0..vis_len.*]) |v| {
            if (v == ref.num) return error.CycleDetected;
        }
        if (vis_len.* < visited.len) {
            visited[vis_len.*] = ref.num;
            vis_len.* += 1;
        }
        var buf: [2048]u8 = undefined;
        const raw = try self.readObjectBytes(hook, ref.num, &buf, scratch);
        const obj = try fw_pdf.lexer.parseIndirectObject(raw.bytes, 0);
        const dict = obj.value.asDict() orelse return error.InvalidPageTree;
        const tv = (try fw_pdf.lexer.dictLookup(dict, "Type")) orelse return error.InvalidPageTree;
        const tn = tv.asName() orelse return error.InvalidPageTree;
        if (fw_pdf.lexer.nameEql(tn, "Page")) {
            counted.* += 1;
            return;
        }
        if (!fw_pdf.lexer.nameEql(tn, "Pages")) return error.InvalidPageTree;
        const kids = try self.resolveKidsArray(hook, dict, &buf, scratch);
        var it = fw_pdf.lexer.ArrayIter.init(kids);
        while (try it.next()) |kid| {
            const kref = kid.asRef() orelse return error.InvalidPageTree;
            try self.walkCount(hook, kref, counted, visited, vis_len, depth + 1, scratch);
        }
    }

    fn resolveKidsArray(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        dict: []const u8,
        out_buf: []u8,
        scratch: []u8,
    ) PdfError![]const u8 {
        const kv = (try fw_pdf.lexer.dictLookup(dict, "Kids")) orelse return error.InvalidPageTree;
        if (kv.asArray()) |a| return a;
        if (kv.asRef()) |r| {
            const raw = try self.readObjectBytes(hook, r.num, out_buf, scratch);
            const obj = try fw_pdf.lexer.parseIndirectObject(raw.bytes, 0);
            return obj.value.asArray() orelse error.InvalidPageTree;
        }
        return error.InvalidPageTree;
    }

    fn extractInfoMetadata(self: *StreamingPdfDocument, hook: BlockReadHook, scratch: []u8) fw_pdf.Metadata {
        var meta = fw_pdf.Metadata{};
        const iref = self.xref.info_ref orelse return meta;
        var buf: [2048]u8 = undefined;
        const raw = self.readObjectBytes(hook, iref.num, &buf, scratch) catch return meta;
        const obj = fw_pdf.lexer.parseIndirectObject(raw.bytes, 0) catch return meta;
        const dict = obj.value.asDict() orelse return meta;
        if (fw_pdf.lexer.dictLookup(dict, "Title") catch null) |tv| {
            if (tv.asString()) |sv| meta.title.len = self.decodePdfStringField(sv, iref, &meta.title.data).len;
        }
        if (fw_pdf.lexer.dictLookup(dict, "Author") catch null) |av| {
            if (av.asString()) |sv| meta.author.len = self.decodePdfStringField(sv, iref, &meta.author.data).len;
        }
        return meta;
    }

    fn locatePage(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        target_index: u32,
        scratch: []u8,
    ) PdfError!LocatedPage {
        const pages_ref = try self.getPagesRootRef(hook, scratch);
        var cur_index: u32 = 0;
        return (try self.walkLocatePage(hook, pages_ref, .{}, target_index, &cur_index, 0, scratch)) orelse error.PageOutOfRange;
    }

    fn walkLocatePage(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        ref: fw_pdf.lexer.ObjRef,
        inh: InheritedPageProps,
        target_index: u32,
        cur_index: *u32,
        depth: u8,
        scratch: []u8,
    ) PdfError!?LocatedPage {
        if (depth >= max_tree_depth) return error.DepthExceeded;
        var buf: [4096]u8 = undefined;
        const raw = try self.readObjectBytes(hook, ref.num, &buf, scratch);
        const obj = try fw_pdf.lexer.parseIndirectObject(raw.bytes, 0);
        const dict = obj.value.asDict() orelse return error.InvalidPageTree;

        var cur = inh;
        if (try fw_pdf.lexer.dictLookup(dict, "MediaBox")) |mv| {
            if (mv.asArray()) |a| cur.media_box = try fw_pdf.pages.parseRectArray(a);
        }
        if (try fw_pdf.lexer.dictLookup(dict, "CropBox")) |cv| {
            if (cv.asArray()) |a| cur.crop_box = try fw_pdf.pages.parseRectArray(a);
        }
        if (try fw_pdf.lexer.dictLookup(dict, "Rotate")) |rv| {
            if (rv.asInt()) |deg| cur.rotate = @intCast(@mod(deg, 360));
        }
        if (aux.findDictRawValueSlice(dict, "Resources")) |rs| {
            cur.setResources(rs);
        }

        const tv = (try fw_pdf.lexer.dictLookup(dict, "Type")) orelse return error.InvalidPageTree;
        const tn = tv.asName() orelse return error.InvalidPageTree;
        if (fw_pdf.lexer.nameEql(tn, "Page")) {
            if (cur_index.* == target_index) {
                var loc = LocatedPage{ .ref = ref, .props = cur };
                if (aux.findDictRawValueSlice(dict, "Contents")) |cs| {
                    const take = @min(cs.len, loc.contents_buf.len);
                    @memcpy(loc.contents_buf[0..take], cs[0..take]);
                    loc.contents_len = take;
                }
                return loc;
            }
            cur_index.* += 1;
            return null;
        }
        if (!fw_pdf.lexer.nameEql(tn, "Pages")) return error.InvalidPageTree;

        // Fast subtree skip using /Count when target lies past this node!
        if (try fw_pdf.lexer.dictLookup(dict, "Count")) |cv| {
            if (cv.asU32()) |sub_cnt| {
                if (target_index >= cur_index.* + sub_cnt) {
                    cur_index.* += sub_cnt;
                    return null;
                }
            }
        }

        var kids_buf: [2048]u8 = undefined;
        const kids = try self.resolveKidsArray(hook, dict, &kids_buf, scratch);
        var it = fw_pdf.lexer.ArrayIter.init(kids);
        while (try it.next()) |kid| {
            const kref = kid.asRef() orelse return error.InvalidPageTree;
            if (try self.walkLocatePage(hook, kref, cur, target_index, cur_index, depth + 1, scratch)) |found| {
                return found;
            }
        }
        return null;
    }

    /// Streams `/Catalog -> /Outlines` over `hook` and resolves destination page
    /// references to 0-based page indices.
    pub noinline fn extractOutlines(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        out_items: []pdf_reading.PdfTocEntry,
        scratch: []u8,
    ) usize {
        if (out_items.len == 0 or !self.isAuthenticated()) return 0;
        const root_ref = self.xref.root_ref orelse return 0;
        var cat_buf: [2048]u8 = undefined;
        const cat_raw = self.readObjectBytes(hook, root_ref.num, &cat_buf, scratch) catch return 0;
        const cat_obj = fw_pdf.lexer.parseIndirectObject(cat_raw.bytes, 0) catch return 0;
        const cat_dict = cat_obj.value.asDict() orelse return 0;
        const out_val = (fw_pdf.lexer.dictLookup(cat_dict, "Outlines") catch null) orelse return 0;
        const out_ref = out_val.asRef() orelse return 0;

        var out_buf: [1024]u8 = undefined;
        const out_raw = self.readObjectBytes(hook, out_ref.num, &out_buf, scratch) catch return 0;
        const out_obj = fw_pdf.lexer.parseIndirectObject(out_raw.bytes, 0) catch return 0;
        const out_dict = out_obj.value.asDict() orelse return 0;
        const first_val = (fw_pdf.lexer.dictLookup(out_dict, "First") catch return 0) orelse return 0;
        const first_ref = first_val.asRef() orelse return 0;

        var visited: [128]u32 = undefined;
        var vis_len: usize = 0;
        var count: usize = 0;
        self.walkOutlineSiblings(hook, first_ref, 0, out_items, &count, &visited, &vis_len, scratch);
        return count;
    }

    fn walkOutlineSiblings(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        start_ref: fw_pdf.lexer.ObjRef,
        depth: u8,
        out_items: []pdf_reading.PdfTocEntry,
        count: *usize,
        visited: *[128]u32,
        vis_len: *usize,
        scratch: []u8,
    ) void {
        if (depth >= 8) return;
        var cur_opt: ?fw_pdf.lexer.ObjRef = start_ref;
        while (cur_opt) |ref| {
            if (count.* >= out_items.len) return;
            for (visited[0..vis_len.*]) |v| {
                if (v == ref.num) return;
            }
            if (vis_len.* >= visited.len) return;
            visited[vis_len.*] = ref.num;
            vis_len.* += 1;

            var buf: [1024]u8 = undefined;
            const raw = self.readObjectBytes(hook, ref.num, &buf, scratch) catch return;
            const obj = fw_pdf.lexer.parseIndirectObject(raw.bytes, 0) catch return;
            const dict = obj.value.asDict() orelse return;

            var title_buf: [pdf_reading.max_pdf_toc_title]u8 = undefined;
            var title_len: usize = 0;
            if (fw_pdf.lexer.dictLookup(dict, "Title") catch null) |tv| {
                if (tv.asString()) |sv| {
                    title_len = self.decodePdfStringField(sv, ref, &title_buf).len;
                }
            }
            var page_idx: u32 = 0;
            if (self.resolveOutlineDestRef(hook, dict, scratch)) |dest_ref| {
                page_idx = self.findPageIndexByRef(hook, dest_ref, scratch) orelse 0;
            }
            if (title_len > 0) {
                out_items[count.*] = pdf_reading.PdfTocEntry.init(title_buf[0..title_len], depth, page_idx);
                count.* += 1;
            }

            if (fw_pdf.lexer.dictLookup(dict, "First") catch null) |fv| {
                if (fv.asRef()) |child| {
                    self.walkOutlineSiblings(hook, child, depth + 1, out_items, count, visited, vis_len, scratch);
                }
            }
            cur_opt = if (fw_pdf.lexer.dictLookup(dict, "Next") catch null) |nv| nv.asRef() else null;
        }
    }

    fn resolveOutlineDestRef(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        dict: []const u8,
        scratch: []u8,
    ) ?fw_pdf.lexer.ObjRef {
        if (fw_pdf.lexer.dictLookup(dict, "Dest") catch null) |dv| {
            if (dv.asArray()) |arr| {
                var it = fw_pdf.lexer.ArrayIter.init(arr);
                if (it.next() catch null) |first| return first.asRef();
            }
        }
        if (fw_pdf.lexer.dictLookup(dict, "A") catch null) |av| {
            var abuf: [512]u8 = undefined;
            const adict: ?[]const u8 = if (av.asDict()) |d| d else if (av.asRef()) |r| blk: {
                const raw = self.readObjectBytes(hook, r.num, &abuf, scratch) catch break :blk null;
                const obj = fw_pdf.lexer.parseIndirectObject(raw.bytes, 0) catch break :blk null;
                break :blk obj.value.asDict();
            } else null;
            if (adict) |ad| {
                if (fw_pdf.lexer.dictLookup(ad, "D") catch null) |dv| {
                    if (dv.asArray()) |arr| {
                        var it = fw_pdf.lexer.ArrayIter.init(arr);
                        if (it.next() catch null) |first| return first.asRef();
                    }
                }
            }
        }
        return null;
    }

    fn findPageIndexByRef(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        target: fw_pdf.lexer.ObjRef,
        scratch: []u8,
    ) ?u32 {
        const pages_ref = self.getPagesRootRef(hook, scratch) catch return null;
        var idx: u32 = 0;
        return self.walkFindRef(hook, pages_ref, target, &idx, 0, scratch);
    }

    fn walkFindRef(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        ref: fw_pdf.lexer.ObjRef,
        target: fw_pdf.lexer.ObjRef,
        cur_idx: *u32,
        depth: u8,
        scratch: []u8,
    ) ?u32 {
        if (depth >= max_tree_depth) return null;
        var buf: [2048]u8 = undefined;
        const raw = self.readObjectBytes(hook, ref.num, &buf, scratch) catch return null;
        const obj = fw_pdf.lexer.parseIndirectObject(raw.bytes, 0) catch return null;
        const dict = obj.value.asDict() orelse return null;
        const tv = (fw_pdf.lexer.dictLookup(dict, "Type") catch null) orelse return null;
        const tn = tv.asName() orelse return null;
        if (fw_pdf.lexer.nameEql(tn, "Page")) {
            if (ref.num == target.num) return cur_idx.*;
            cur_idx.* += 1;
            return null;
        }
        if (!fw_pdf.lexer.nameEql(tn, "Pages")) return null;
        var kbuf: [2048]u8 = undefined;
        const kids = self.resolveKidsArray(hook, dict, &kbuf, scratch) catch return null;
        var it = fw_pdf.lexer.ArrayIter.init(kids);
        while (it.next() catch null) |kid| {
            const kref = kid.asRef() orelse return null;
            if (self.walkFindRef(hook, kref, target, cur_idx, depth + 1, scratch)) |found| return found;
        }
        return null;
    }

    /// Materializes ONLY `page_index` and its transitive `/Contents` + `/Resources`
    /// closure into a self-contained single-page PDF in `out_pdf`.
    /// Decrypts streams on the fly when authenticated so `fw_pdf` renders directly.
    pub noinline fn materializePageMiniPdf(
        self: *StreamingPdfDocument,
        hook: BlockReadHook,
        page_index: u32,
        out_pdf: []u8,
        scratch: []u8,
    ) PdfError![]const u8 {
        if (!self.isAuthenticated()) return error.EncryptedPdf;
        if (page_index >= self.page_count) return error.PageOutOfRange;
        if (out_pdf.len < 1024 or scratch.len < 4096) return error.BufferTooSmall;

        const loc = try self.locatePage(hook, page_index, scratch);

        // BFS closure of indirect objects reachable from page's Contents & Resources.
        var queue: [max_closure_objs]u32 = undefined;
        var q_head: usize = 0;
        var q_tail: usize = 0;
        var visited: [max_closure_objs]u32 = undefined;
        var vis_cnt: usize = 0;
        var max_id: u32 = loc.ref.num;

        if (loc.contents_len > 0) {
            aux.collectRefsInSlice(loc.contents_buf[0..loc.contents_len], &queue, &q_tail, &visited, &vis_cnt, &max_id, loc.ref.num);
        }
        if (loc.props.resourcesSlice()) |rs| {
            aux.collectRefsInSlice(rs, &queue, &q_tail, &visited, &vis_cnt, &max_id, loc.ref.num);
        }

        const cat_id: u32 = max_id + 1000;
        const pages_id: u32 = max_id + 1001;

        var pos: usize = 0;
        const Rec = struct { obj_num: u32, offset: usize };
        var recs: [max_closure_objs + 4]Rec = undefined;
        var rec_cnt: usize = 0;

        try aux.appendBytes(out_pdf, &pos, "%PDF-1.7\n");

        // 1. Synthetic Catalog
        recs[rec_cnt] = .{ .obj_num = cat_id, .offset = pos };
        rec_cnt += 1;
        try aux.appendUint(out_pdf, &pos, cat_id);
        try aux.appendBytes(out_pdf, &pos, " 0 obj\n<< /Type /Catalog /Pages ");
        try aux.appendUint(out_pdf, &pos, pages_id);
        try aux.appendBytes(out_pdf, &pos, " 0 R >>\nendobj\n");

        // 2. Synthetic Pages root with single kid
        recs[rec_cnt] = .{ .obj_num = pages_id, .offset = pos };
        rec_cnt += 1;
        try aux.appendUint(out_pdf, &pos, pages_id);
        try aux.appendBytes(out_pdf, &pos, " 0 obj\n<< /Type /Pages /Kids [");
        try aux.appendUint(out_pdf, &pos, loc.ref.num);
        try aux.appendBytes(out_pdf, &pos, " 0 R] /Count 1 >>\nendobj\n");

        // 3. Page object with inherited boxes, rotation, resources, and contents
        recs[rec_cnt] = .{ .obj_num = loc.ref.num, .offset = pos };
        rec_cnt += 1;
        const mb = loc.props.media_box orelse fw_pdf.pages.default_media_box;
        const cb = loc.props.crop_box orelse mb;
        const rot = loc.props.rotate orelse 0;
        try aux.appendUint(out_pdf, &pos, loc.ref.num);
        try aux.appendBytes(out_pdf, &pos, " 0 obj\n<< /Type /Page /Parent ");
        try aux.appendUint(out_pdf, &pos, pages_id);
        try aux.appendBytes(out_pdf, &pos, " 0 R /MediaBox [");
        try aux.appendFixed2(out_pdf, &pos, mb.x0);
        try aux.appendBytes(out_pdf, &pos, " ");
        try aux.appendFixed2(out_pdf, &pos, mb.y0);
        try aux.appendBytes(out_pdf, &pos, " ");
        try aux.appendFixed2(out_pdf, &pos, mb.x1);
        try aux.appendBytes(out_pdf, &pos, " ");
        try aux.appendFixed2(out_pdf, &pos, mb.y1);
        try aux.appendBytes(out_pdf, &pos, "] /CropBox [");
        try aux.appendFixed2(out_pdf, &pos, cb.x0);
        try aux.appendBytes(out_pdf, &pos, " ");
        try aux.appendFixed2(out_pdf, &pos, cb.y0);
        try aux.appendBytes(out_pdf, &pos, " ");
        try aux.appendFixed2(out_pdf, &pos, cb.x1);
        try aux.appendBytes(out_pdf, &pos, " ");
        try aux.appendFixed2(out_pdf, &pos, cb.y1);
        try aux.appendBytes(out_pdf, &pos, "] /Rotate ");
        try aux.appendInt(out_pdf, &pos, rot);
        if (loc.props.resourcesSlice()) |rs| {
            try aux.appendBytes(out_pdf, &pos, " /Resources ");
            try aux.appendBytes(out_pdf, &pos, rs);
        }
        if (loc.contents_len > 0) {
            try aux.appendBytes(out_pdf, &pos, " /Contents ");
            try aux.appendBytes(out_pdf, &pos, loc.contents_buf[0..loc.contents_len]);
        }
        try aux.appendBytes(out_pdf, &pos, " >>\nendobj\n");

        // 4. Emit closure objects (decrypting streams on-the-fly if encrypted).
        const obj_half = scratch.len / 2;
        const obj_stage = scratch[0..obj_half];
        const obj_work = scratch[obj_half..];

        while (q_head < q_tail) {
            const oid = queue[q_head];
            q_head += 1;
            const raw = self.readObjectBytes(hook, oid, obj_stage, obj_work) catch continue;
            if (rec_cnt >= recs.len) break;
            recs[rec_cnt] = .{ .obj_num = oid, .offset = pos };
            rec_cnt += 1;

            if (fw_pdf.lexer.parseIndirectObject(raw.bytes, 0)) |parsed| {
                switch (parsed.value) {
                    .dict => |d| aux.collectDictRefsSkipParent(d, &queue, &q_tail, &visited, &vis_cnt, &max_id, loc.ref.num),
                    .array => |a| aux.collectRefsInSlice(a, &queue, &q_tail, &visited, &vis_cnt, &max_id, loc.ref.num),
                    .stream => |s| {
                        aux.collectDictRefsSkipParent(s.dict_bytes, &queue, &q_tail, &visited, &vis_cnt, &max_id, loc.ref.num);
                        if (self.sec) |*handler| {
                            const dec = handler.decryptStream(raw.obj_num, raw.gen, s.raw_data, obj_work) catch return error.CorruptStream;
                            try aux.emitDecryptedStreamObj(out_pdf, &pos, oid, s.dict_bytes, dec);
                            continue;
                        }
                    },
                    else => {},
                }
            } else |_| {}

            try aux.appendBytes(out_pdf, &pos, raw.bytes);
            if (raw.bytes.len == 0 or raw.bytes[raw.bytes.len - 1] != '\n') {
                try aux.appendBytes(out_pdf, &pos, "\n");
            }
        }

        // 5. Classic sparse xref table (each object as its own `<num> 1` subsection!)
        const xref_off = pos;
        try aux.appendBytes(out_pdf, &pos, "xref\n0 1\n0000000000 65535 f \n");
        var max_written: u32 = pages_id;
        for (recs[0..rec_cnt]) |r| {
            if (r.obj_num > max_written) max_written = r.obj_num;
            try aux.appendUint(out_pdf, &pos, r.obj_num);
            try aux.appendBytes(out_pdf, &pos, " 1\n");
            try aux.appendZeroPad10(out_pdf, &pos, r.offset);
            try aux.appendBytes(out_pdf, &pos, " 00000 n \n");
        }
        try aux.appendBytes(out_pdf, &pos, "trailer\n<< /Size ");
        try aux.appendUint(out_pdf, &pos, max_written + 1);
        try aux.appendBytes(out_pdf, &pos, " /Root ");
        try aux.appendUint(out_pdf, &pos, cat_id);
        try aux.appendBytes(out_pdf, &pos, " 0 R >>\nstartxref\n");
        try aux.appendUint(out_pdf, &pos, xref_off);
        try aux.appendBytes(out_pdf, &pos, "\n%%EOF\n");

        return out_pdf[0..pos];
    }
};

test "StreamingPdfDocument opens >3 MiB virtual PDF with TOC, materializes single page, renders & reflows" {
    _ = aux;
    // Construct a virtual 3.1 MiB PDF where objects sit past a 3 MiB gap!
    const VirtualLargePdf = struct {
        const gap_size: u64 = 3_000_000; // > 2 MiB!
        const header = "%PDF-1.7\n";
        body: [4096]u8 = undefined,
        body_len: usize = 0,
        bytes_read: u64 = 0,

        fn init() !@This() {
            var self = @This(){};
            var pos: usize = 0;
            const base: u64 = gap_size;
            const put = struct {
                fn f(dst: []u8, c: *usize, s: []const u8) void {
                    @memcpy(dst[c.* .. c.* + s.len], s);
                    c.* += s.len;
                }
            }.f;

            const off1 = base + pos;
            put(&self.body, &pos, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R /Outlines 7 0 R >>\nendobj\n");
            const off2 = base + pos;
            put(&self.body, &pos, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 64 64] >>\nendobj\n");
            const off3 = base + pos;
            put(&self.body, &pos, "3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>\nendobj\n");
            const stm = "0 g 10 10 44 44 re f BT /F1 12 Tf 10 50 Td (Streamed Textbook) Tj ET\n";
            const off4 = base + pos;
            const o4 = try std.fmt.bufPrint(self.body[pos..], "4 0 obj\n<< /Length {d} >>\nstream\n{s}endstream\nendobj\n", .{ stm.len, stm });
            pos += o4.len;
            const off5 = base + pos;
            put(&self.body, &pos, "5 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n");
            const off6 = base + pos;
            put(&self.body, &pos, "6 0 obj\n<< /Title (Big Textbook) /Author (RA8) >>\nendobj\n");
            const off7 = base + pos;
            put(&self.body, &pos, "7 0 obj\n<< /Type /Outlines /First 8 0 R /Last 8 0 R /Count 1 >>\nendobj\n");
            const off8 = base + pos;
            put(&self.body, &pos, "8 0 obj\n<< /Title (Chapter 1) /Parent 7 0 R /Dest [3 0 R /Fit] >>\nendobj\n");

            const xref_off = base + pos;
            const xr = try std.fmt.bufPrint(
                self.body[pos..],
                "xref\n0 9\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \ntrailer\n<< /Size 9 /Root 1 0 R /Info 6 0 R >>\nstartxref\n{d}\n%%EOF\n",
                .{ off1, off2, off3, off4, off5, off6, off7, off8, xref_off },
            );
            pos += xr.len;
            self.body_len = pos;
            return self;
        }

        fn totalSize(self: *const @This()) u64 {
            return gap_size + self.body_len;
        }

        fn readAt(raw: ?*anyopaque, offset: u64, dst: []u8) usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const total = self.totalSize();
            if (offset >= total) return 0;
            const take: usize = @intCast(@min(@as(u64, dst.len), total - offset));
            for (0..take) |i| {
                const p = offset + i;
                if (p < header.len) {
                    dst[i] = header[@intCast(p)];
                } else if (p < gap_size) {
                    dst[i] = '%';
                } else {
                    dst[i] = self.body[@intCast(p - gap_size)];
                }
            }
            self.bytes_read += take;
            return take;
        }
    };

    var vpdf = try VirtualLargePdf.init();
    const hook = BlockReadHook{
        .ctx = &vpdf,
        .file_size = vpdf.totalSize(),
        .read_at = VirtualLargePdf.readAt,
    };
    try std.testing.expect(hook.file_size > 3_000_000);

    var scratch: [32 * 1024]u8 = undefined;
    var sdoc = StreamingPdfDocument{};
    try sdoc.open(hook, &scratch);
    try std.testing.expectEqual(@as(u32, 1), sdoc.page_count);
    try std.testing.expectEqualStrings("Big Textbook", sdoc.metadata.title.slice());
    try std.testing.expectEqualStrings("RA8", sdoc.metadata.author.slice());
    // Never slurped the 3 MiB file!
    try std.testing.expect(vpdf.bytes_read < 32 * 1024);

    // Extract TOC outlines over BlockReadHook.
    var toc: [8]pdf_reading.PdfTocEntry = undefined;
    const toc_n = sdoc.extractOutlines(hook, &toc, &scratch);
    try std.testing.expectEqual(@as(usize, 1), toc_n);
    try std.testing.expectEqualStrings("Chapter 1", toc[0].title());
    try std.testing.expectEqual(@as(u32, 0), toc[0].page_index);

    // Materialize single-page mini-PDF and render + extract reflow text via fw_pdf!
    var mini_buf: [16 * 1024]u8 = undefined;
    const mini = try sdoc.materializePageMiniPdf(hook, 0, &mini_buf, &scratch);
    var mini_xref: [64]fw_pdf.XrefEntry = undefined;
    const doc = try fw_pdf.Document.open(mini, &mini_xref, &scratch);
    const pg = try fw_pdf.pages.getPage(&doc, 0, &scratch);
    var content_buf: [4096]u8 = undefined;
    var reflow_out: [256]u8 = undefined;
    const reflow = try fw_pdf.extractReflowText(&doc, pg, &reflow_out, &content_buf, &scratch);
    try std.testing.expect(std.mem.indexOf(u8, reflow, "Streamed Textbook") != null);
}

test "StreamingPdfDocument detects /Encrypt, returns error.EncryptedPdf, and unlocks with user password" {
    // Build a real RC4-40 (V=1, R=2) encrypted PDF with user password "secret".
    const file_id = "0123456789ABCDEF";
    const o_val: [32]u8 = @splat(0x42);
    const p_val: i32 = -4;
    var fkey: [5]u8 = undefined;
    fw_pdf.security.deriveFileKeyR2to4("secret", &o_val, p_val, file_id, 2, 5, true, &fkey);
    var u_val: [32]u8 = undefined;
    fw_pdf.security.rc4Apply(&fkey, &fw_pdf.security.pdf_padding, &u_val);

    // Encrypt content stream for object 4 gen 0.
    const plain_stm = "0 g 4 4 24 24 re f\n";
    var okey: [16]u8 = undefined;
    const okey_len = fw_pdf.security.deriveObjectKey(&fkey, 4, 0, false, &okey);
    var enc_stm: [plain_stm.len]u8 = undefined;
    fw_pdf.security.rc4Apply(okey[0..okey_len], plain_stm, &enc_stm);

    var o_hex: [64]u8 = undefined;
    var u_hex: [64]u8 = undefined;
    var id_hex: [32]u8 = undefined;
    const hex_chars = "0123456789ABCDEF";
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

    var buf: [2048]u8 = undefined;
    var pos: usize = 0;
    try aux.appendBytes(&buf, &pos, "%PDF-1.4\n");
    const off1 = pos;
    try aux.appendBytes(&buf, &pos, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = pos;
    try aux.appendBytes(&buf, &pos, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
    const off3 = pos;
    try aux.appendBytes(&buf, &pos, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 32 32] /Contents 4 0 R >>\nendobj\n");
    const off4 = pos;
    const o4h = try std.fmt.bufPrint(buf[pos..], "4 0 obj\n<< /Length {d} >>\nstream\n", .{enc_stm.len});
    pos += o4h.len;
    try aux.appendBytes(&buf, &pos, &enc_stm);
    try aux.appendBytes(&buf, &pos, "\nendstream\nendobj\n");
    const off5 = pos;
    const o5 = try std.fmt.bufPrint(
        buf[pos..],
        "5 0 obj\n<< /Filter /Standard /V 1 /R 2 /Length 40 /P {d} /O <{s}> /U <{s}> >>\nendobj\n",
        .{ p_val, o_hex, u_hex },
    );
    pos += o5.len;
    const xref_off = pos;
    const xr = try std.fmt.bufPrint(
        buf[pos..],
        "xref\n0 6\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \ntrailer\n<< /Size 6 /Root 1 0 R /Encrypt 5 0 R /ID [<{s}> <{s}>] >>\nstartxref\n{d}\n%%EOF\n",
        .{ off1, off2, off3, off4, off5, id_hex, id_hex, xref_off },
    );
    pos += xr.len;

    var src = pdf_xref.SliceBlockSource.init(buf[0..pos]);
    const hook = src.hook();
    var scratch: [16 * 1024]u8 = undefined;
    var sdoc = StreamingPdfDocument{};

    // Open MUST return honest error.EncryptedPdf (never silent garbage!).
    try std.testing.expectError(error.EncryptedPdf, sdoc.open(hook, &scratch));
    try std.testing.expect(sdoc.isEncrypted());
    try std.testing.expect(!sdoc.isAuthenticated());
    try std.testing.expectEqual(pdf_reading.EncryptionStatus.password_required, sdoc.encryption_status);

    // Wrong password rejected honestly.
    try std.testing.expectError(error.InvalidPassword, sdoc.authenticate(hook, "wrong", &scratch));
    // Correct password unlocks, materializes decrypted mini-PDF, and renders dark pixels!
    try sdoc.authenticate(hook, "secret", &scratch);
    try std.testing.expect(sdoc.isAuthenticated());
    try std.testing.expectEqual(@as(u32, 1), sdoc.page_count);

    var mini_buf: [8192]u8 = undefined;
    const mini = try sdoc.materializePageMiniPdf(hook, 0, &mini_buf, &scratch);
    var mini_xref: [32]fw_pdf.XrefEntry = undefined;
    const doc = try fw_pdf.Document.open(mini, &mini_xref, &scratch);
    const pg = try fw_pdf.pages.getPage(&doc, 0, &scratch);
    var band: [32 * 32]u8 = undefined;
    var canvas = try fw_pdf.BandCanvas.init(&band, 32, 0, 32, 32);
    var content_buf: [2048]u8 = undefined;
    try fw_pdf.renderPageBand(&doc, pg, &canvas, &content_buf, &scratch);
    try std.testing.expectEqual(@as(u8, 0), canvas.getPixel(16, 16));
    try std.testing.expectEqual(@as(u8, 255), canvas.getPixel(1, 1));
}
