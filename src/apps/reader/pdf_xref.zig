//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming/paged PDF cross-reference table (`PagedXrefIndex`) and
//! random-access `BlockReadHook` for >2 MiB PDFs and >65,536-object tables.
//! Never slurps the full PDF into RAM: indexes classic `xref` subsections in
//! O(1) RAM per subsection, supports PDF 1.5 `/Type /XRef` streams, hybrid
//! `/XRefStm`, incremental `/Prev` chains, and explicit `/Encrypt` detection.

const std = @import("std");
const fw_pdf = @import("fw_pdf");

pub const PdfError = fw_pdf.PdfError || error{
    EncryptedPdf,
    StreamReadError,
};

pub const ReadAtFn = *const fn (ctx: ?*anyopaque, offset: u64, dst: []u8) usize;

/// Random-access byte source hook for SD/FAT32/flash/virtual >2 MiB documents.
/// Binary-compatible with `stream_zip.ReadAtHook`.
pub const BlockReadHook = struct {
    ctx: ?*anyopaque = null,
    file_size: u64 = 0,
    read_at: ReadAtFn,

    pub fn readAt(self: BlockReadHook, offset: u64, dst: []u8) usize {
        if (dst.len == 0 or offset >= self.file_size) return 0;
        const avail = self.file_size - offset;
        const capped: usize = @intCast(@min(@as(u64, dst.len), avail));
        const got = self.read_at(self.ctx, offset, dst[0..capped]);
        return @min(got, capped);
    }

    pub fn readExact(self: BlockReadHook, offset: u64, dst: []u8) bool {
        if (dst.len == 0) return true;
        var done: usize = 0;
        while (done < dst.len) {
            const n = self.readAt(offset + done, dst[done..]);
            if (n == 0) return false;
            done += n;
        }
        return true;
    }

    /// Zero-cost adapter from `stream_zip.ReadAtHook` or any compatible hook.
    pub fn fromReadAtHook(src: anytype) BlockReadHook {
        return .{
            .ctx = src.ctx,
            .file_size = src.file_size,
            .read_at = src.read_at,
        };
    }
};

/// In-memory byte-slice `BlockReadHook` adapter with read telemetry.
pub const SliceBlockSource = struct {
    data: []const u8,
    bytes_read: u64 = 0,
    read_calls: u64 = 0,

    pub fn init(data: []const u8) SliceBlockSource {
        return .{ .data = data };
    }

    pub fn hook(self: *SliceBlockSource) BlockReadHook {
        return .{
            .ctx = self,
            .file_size = self.data.len,
            .read_at = readAtImpl,
        };
    }

    fn readAtImpl(raw: ?*anyopaque, offset: u64, dst: []u8) usize {
        const self: *SliceBlockSource = @ptrCast(@alignCast(raw orelse return 0));
        self.read_calls +|= 1;
        if (offset >= self.data.len) return 0;
        const start: usize = @intCast(offset);
        const take = @min(dst.len, self.data.len - start);
        @memcpy(dst[0..take], self.data[start .. start + take]);
        self.bytes_read +|= take;
        return take;
    }
};

pub const max_xref_sections: usize = 64;
pub const max_xref_streams: usize = 8;
pub const max_stream_index_pairs: usize = 16;
pub const cache_slots: usize = 128;

pub const ClassicSection = struct {
    first_obj: u32 = 0,
    count: u32 = 0,
    data_offset: u64 = 0,
    stride: u8 = 0, // 20 or 19 for O(1) direct seek; 0 for irregular line scan
    order: u8 = 0,
};

pub const XrefStreamDesc = struct {
    stream_offset: u64 = 0,
    order: u8 = 0,
    w: [3]u8 = .{ 0, 0, 0 },
    pair_count: u8 = 0,
    pairs: [max_stream_index_pairs][2]u32 = undefined,

    pub fn rowIndexFor(self: *const XrefStreamDesc, obj_num: u32) ?usize {
        var row: usize = 0;
        for (self.pairs[0..self.pair_count]) |p| {
            const first = p[0];
            const count = p[1];
            if (obj_num >= first and obj_num - first < count) {
                return row + (obj_num - first);
            }
            row += count;
        }
        return null;
    }
};

const CacheSlot = struct {
    valid: bool = false,
    entry: fw_pdf.XrefEntry = .{},
};

pub const PagedXrefIndex = struct {
    version: fw_pdf.xref.PdfVersion = .{},
    sections: [max_xref_sections]ClassicSection = undefined,
    section_count: usize = 0,
    streams: [max_xref_streams]XrefStreamDesc = undefined,
    stream_count: usize = 0,
    cache: [cache_slots]CacheSlot = @splat(.{}),
    root_ref: ?fw_pdf.lexer.ObjRef = null,
    info_ref: ?fw_pdf.lexer.ObjRef = null,
    encrypt_ref: ?fw_pdf.lexer.ObjRef = null,
    has_encrypt: bool = false,
    encrypt_dict_buf: [512]u8 = @splat(0),
    encrypt_dict_len: usize = 0,
    file_id: [64]u8 = @splat(0),
    file_id_len: usize = 0,
    update_count: u8 = 0,
    total_entries: u64 = 0,
    max_obj_num: u32 = 0,

    pub fn encryptDictSlice(self: *const PagedXrefIndex) ?[]const u8 {
        if (self.encrypt_dict_len == 0) return null;
        return self.encrypt_dict_buf[0..self.encrypt_dict_len];
    }

    pub fn fileIdSlice(self: *const PagedXrefIndex) []const u8 {
        return self.file_id[0..self.file_id_len];
    }

    /// Streams only the PDF header, tail (`startxref`), and XRef section headers
    /// over `hook` without slurping the file. Supports >65,536 objects in O(1) RAM.
    pub noinline fn open(hook: BlockReadHook, scratch: []u8) PdfError!PagedXrefIndex {
        if (hook.file_size < 16) return error.InvalidHeader;

        var hdr_buf: [1024]u8 = undefined;
        const hdr_n = hook.readAt(0, &hdr_buf);
        if (hdr_n < 8) return error.InvalidHeader;
        const version = try fw_pdf.xref.parseHeader(hdr_buf[0..hdr_n]);

        var tail_buf: [2048]u8 = undefined;
        const tail_len: usize = @intCast(@min(hook.file_size, tail_buf.len));
        const tail_off = hook.file_size - tail_len;
        if (!hook.readExact(tail_off, tail_buf[0..tail_len])) return error.StreamReadError;
        const start_xref = try fw_pdf.xref.findStartXref(tail_buf[0..tail_len]);

        var idx = PagedXrefIndex{ .version = version };
        var visited: [32]u64 = undefined;
        var visited_cnt: usize = 0;

        var cur_off: ?u64 = start_xref;
        while (cur_off) |off| {
            if (visited_cnt >= visited.len) return error.CycleDetected;
            for (visited[0..visited_cnt]) |prev| {
                if (prev == off) return error.CycleDetected;
            }
            visited[visited_cnt] = off;
            const order: u8 = @intCast(visited_cnt);
            visited_cnt += 1;
            idx.update_count = @intCast(visited_cnt);
            cur_off = try idx.indexXrefAt(hook, off, order, scratch);
        }

        if (idx.root_ref == null) return error.InvalidXref;
        return idx;
    }

    /// Resolves `obj_num` using the hot cache first, then O(1) paged seek into
    /// classic XRef subsections or on-demand PDF 1.5 XRef stream decode.
    pub noinline fn findEntry(
        self: *PagedXrefIndex,
        hook: BlockReadHook,
        obj_num: u32,
        scratch: []u8,
    ) PdfError!?fw_pdf.XrefEntry {
        const slot = &self.cache[obj_num % cache_slots];
        if (slot.valid and slot.entry.obj_num == obj_num) {
            return slot.entry;
        }

        var order: u8 = 0;
        while (order < self.update_count) : (order += 1) {
            for (self.sections[0..self.section_count]) |sec| {
                if (sec.order != order) continue;
                if (obj_num >= sec.first_obj and obj_num - sec.first_obj < sec.count) {
                    if (try lookupInClassicSection(hook, sec, obj_num)) |ent| {
                        slot.* = .{ .valid = true, .entry = ent };
                        return ent;
                    }
                }
            }
            for (self.streams[0..self.stream_count]) |*st| {
                if (st.order != order) continue;
                if (st.rowIndexFor(obj_num)) |row_idx| {
                    if (try lookupInXrefStream(hook, st, obj_num, row_idx, scratch)) |ent| {
                        slot.* = .{ .valid = true, .entry = ent };
                        return ent;
                    }
                }
            }
        }
        return null;
    }

    fn indexXrefAt(
        self: *PagedXrefIndex,
        hook: BlockReadHook,
        offset: u64,
        order: u8,
        scratch: []u8,
    ) PdfError!?u64 {
        if (offset >= hook.file_size) return error.InvalidXref;
        var probe: [128]u8 = undefined;
        const n = hook.readAt(offset, &probe);
        if (n < 4) return error.InvalidXref;
        var lex = fw_pdf.lexer.Lexer.init(probe[0..n]);
        lex.skipWhitespaceAndComments();
        if (lex.pos + 4 <= n and std.mem.eql(u8, probe[lex.pos .. lex.pos + 4], "xref")) {
            return self.indexClassicXref(hook, offset + lex.pos, order, scratch);
        }
        return self.indexXrefStream(hook, offset, order, scratch);
    }

    fn indexClassicXref(
        self: *PagedXrefIndex,
        hook: BlockReadHook,
        xref_start: u64,
        order: u8,
        scratch: []u8,
    ) PdfError!?u64 {
        var cur: u64 = xref_start + 4; // skip "xref"
        var win: [512]u8 = undefined;

        while (cur < hook.file_size) {
            const n = hook.readAt(cur, &win);
            if (n == 0) return error.InvalidXref;
            var lex = fw_pdf.lexer.Lexer.init(win[0..n]);
            lex.skipWhitespaceAndComments();
            if (lex.pos >= n) {
                cur += n;
                continue;
            }
            if (lex.pos + 7 <= n and std.mem.eql(u8, win[lex.pos .. lex.pos + 7], "trailer")) {
                cur += lex.pos;
                break;
            }

            const first_tok = try lex.nextToken();
            const cnt_tok = try lex.nextToken();
            const first_num: u32 = switch (first_tok) {
                .integer => |v| if (v >= 0 and v <= std.math.maxInt(u32)) @intCast(v) else return error.InvalidXref,
                else => return error.InvalidXref,
            };
            const count: u32 = switch (cnt_tok) {
                .integer => |v| if (v >= 0 and v <= 10_000_000) @intCast(v) else return error.InvalidXref,
                else => return error.InvalidXref,
            };

            lex.skipWhitespaceAndComments();
            const entries_off = cur + lex.pos;

            if (count == 0) {
                cur = entries_off;
                continue;
            }

            if (self.section_count >= max_xref_sections) return error.LimitExceeded;

            const detected = try detectSectionStrideAndAdvance(hook, entries_off, count);
            self.sections[self.section_count] = .{
                .first_obj = first_num,
                .count = count,
                .data_offset = entries_off,
                .stride = detected.stride,
                .order = order,
            };
            self.section_count += 1;
            self.total_entries +|= count;
            const last_obj = first_num +| (count -| 1);
            if (last_obj > self.max_obj_num) self.max_obj_num = last_obj;
            cur = detected.next_offset;
        }

        var tr_buf: [4096]u8 = undefined;
        const tr_n = hook.readAt(cur, &tr_buf);
        if (tr_n < 7) return error.InvalidXref;
        var tlex = fw_pdf.lexer.Lexer.init(tr_buf[0..tr_n]);
        const tr_kw = try tlex.nextToken();
        if (tr_kw != .keyword or !std.mem.eql(u8, tr_kw.keyword, "trailer")) return error.InvalidXref;
        const tr_val = try tlex.parseValue(0);
        const tr_dict = tr_val.asDict() orelse return error.InvalidXref;
        try self.applyTrailerDict(tr_dict);

        if (try fw_pdf.lexer.dictLookup(tr_dict, "XRefStm")) |xsv| {
            if (xsv.asInt()) |xoff| {
                if (xoff >= 0 and @as(u64, @intCast(xoff)) < hook.file_size) {
                    _ = try self.indexXrefStream(hook, @intCast(xoff), order, scratch);
                }
            }
        }

        if (try fw_pdf.lexer.dictLookup(tr_dict, "Prev")) |pv| {
            if (pv.asInt()) |poff| {
                if (poff >= 0) return @intCast(poff);
            }
        }
        return null;
    }

    fn indexXrefStream(
        self: *PagedXrefIndex,
        hook: BlockReadHook,
        offset: u64,
        order: u8,
        scratch: []u8,
    ) PdfError!?u64 {
        if (self.stream_count >= max_xref_streams) return error.LimitExceeded;
        if (scratch.len < 256) return error.BufferTooSmall;
        const read_cap = @min(scratch.len, 16 * 1024);
        const n = hook.readAt(offset, scratch[0..read_cap]);
        if (n < 16) return error.InvalidXref;
        const obj = try fw_pdf.lexer.parseIndirectObject(scratch[0..n], 0);
        const stm = switch (obj.value) {
            .stream => |s| s,
            else => return error.InvalidXref,
        };
        const type_val = (try fw_pdf.lexer.dictLookup(stm.dict_bytes, "Type")) orelse return error.InvalidXref;
        const type_name = type_val.asName() orelse return error.InvalidXref;
        if (!fw_pdf.lexer.nameEql(type_name, "XRef")) return error.InvalidXref;

        try self.applyTrailerDict(stm.dict_bytes);

        const size_val = (try fw_pdf.lexer.dictLookup(stm.dict_bytes, "Size")) orelse return error.InvalidXref;
        const size_u32 = size_val.asU32() orelse return error.InvalidXref;

        const w_val = (try fw_pdf.lexer.dictLookup(stm.dict_bytes, "W")) orelse return error.InvalidXref;
        const w_arr = w_val.asArray() orelse return error.InvalidXref;
        var w_it = fw_pdf.lexer.ArrayIter.init(w_arr);
        var w: [3]u8 = .{ 0, 0, 0 };
        for (0..3) |i| {
            const v = (try w_it.next()) orelse return error.InvalidXref;
            const wn = v.asU32() orelse return error.InvalidXref;
            if (wn > 8) return error.InvalidXref;
            w[i] = @intCast(wn);
        }
        if (@as(usize, w[0]) + w[1] + w[2] == 0) return error.InvalidXref;

        var desc = XrefStreamDesc{
            .stream_offset = offset,
            .order = order,
            .w = w,
        };
        if (try fw_pdf.lexer.dictLookup(stm.dict_bytes, "Index")) |idx_v| {
            const arr = idx_v.asArray() orelse return error.InvalidXref;
            var it = fw_pdf.lexer.ArrayIter.init(arr);
            while (try it.next()) |first_v| {
                const cnt_v = (try it.next()) orelse return error.InvalidXref;
                if (desc.pair_count >= max_stream_index_pairs) return error.LimitExceeded;
                const first = first_v.asU32() orelse return error.InvalidXref;
                const cnt = cnt_v.asU32() orelse return error.InvalidXref;
                desc.pairs[desc.pair_count] = .{ first, cnt };
                desc.pair_count += 1;
                self.total_entries +|= cnt;
                if (cnt > 0 and first +| (cnt - 1) > self.max_obj_num) {
                    self.max_obj_num = first +| (cnt - 1);
                }
            }
        } else {
            desc.pairs[0] = .{ 0, size_u32 };
            desc.pair_count = 1;
            self.total_entries +|= size_u32;
            if (size_u32 > 0 and size_u32 - 1 > self.max_obj_num) {
                self.max_obj_num = size_u32 - 1;
            }
        }

        self.streams[self.stream_count] = desc;
        self.stream_count += 1;

        if (try fw_pdf.lexer.dictLookup(stm.dict_bytes, "Prev")) |pv| {
            if (pv.asInt()) |poff| {
                if (poff >= 0) return @intCast(poff);
            }
        }
        return null;
    }

    fn applyTrailerDict(self: *PagedXrefIndex, dict: []const u8) PdfError!void {
        if (self.root_ref == null) {
            if (try fw_pdf.lexer.dictLookup(dict, "Root")) |v| self.root_ref = v.asRef();
        }
        if (self.info_ref == null) {
            if (try fw_pdf.lexer.dictLookup(dict, "Info")) |v| self.info_ref = v.asRef();
        }
        if (!self.has_encrypt) {
            if (try fw_pdf.lexer.dictLookup(dict, "Encrypt")) |v| {
                self.has_encrypt = true;
                if (v.asRef()) |r| {
                    self.encrypt_ref = r;
                } else if (v.asDict()) |d| {
                    const take = @min(d.len, self.encrypt_dict_buf.len);
                    @memcpy(self.encrypt_dict_buf[0..take], d[0..take]);
                    self.encrypt_dict_len = take;
                }
            }
        }
        if (self.file_id_len == 0) {
            if (try fw_pdf.lexer.dictLookup(dict, "ID")) |v| {
                if (v.asArray()) |arr| {
                    var it = fw_pdf.lexer.ArrayIter.init(arr);
                    if (try it.next()) |first_id| {
                        if (first_id.asString()) |sv| {
                            const dec = sv.decode(&self.file_id) catch &.{};
                            self.file_id_len = dec.len;
                        }
                    }
                }
            }
        }
    }
};

/// Fast trailer `/Encrypt` check for resident PDF slices so encrypted documents
/// are always detected explicitly even if `fw_pdf` rejects an unsupported cipher.
pub fn detectTrailerEncrypt(data: []const u8) bool {
    const tail_len = @min(data.len, 8192);
    const tail = data[data.len - tail_len ..];
    if (std.mem.lastIndexOf(u8, tail, "trailer")) |tpos| {
        var lex = fw_pdf.lexer.Lexer.initAt(tail, tpos + 7);
        if (lex.parseValue(0)) |val| {
            if (val.asDict()) |d| {
                if ((fw_pdf.lexer.dictLookup(d, "Encrypt") catch null) != null) return true;
            }
        } else |_| {}
    }
    const start_xref = fw_pdf.xref.findStartXref(data) catch return false;
    if (start_xref < data.len) {
        if (fw_pdf.lexer.parseIndirectObject(data, @intCast(start_xref))) |obj| {
            if (obj.value == .stream) {
                if ((fw_pdf.lexer.dictLookup(obj.value.stream.dict_bytes, "Encrypt") catch null) != null) {
                    return true;
                }
            }
        } else |_| {}
    }
    return false;
}

const StrideProbe = struct {
    stride: u8,
    next_offset: u64,
};

fn detectSectionStrideAndAdvance(hook: BlockReadHook, entries_off: u64, count: u32) PdfError!StrideProbe {
    var first_line: [32]u8 = undefined;
    const n0 = hook.readAt(entries_off, &first_line);
    if (n0 < 18) return error.InvalidXref;

    const first_len = measureFixedEntryStride(first_line[0..n0]);
    if (first_len == 19 or first_len == 20) {
        const stride_u64: u64 = first_len;
        const last_off = entries_off + @as(u64, count - 1) * stride_u64;
        const end_off = entries_off + @as(u64, count) * stride_u64;
        if (end_off <= hook.file_size) {
            var last_line: [24]u8 = undefined;
            const nl = hook.readAt(last_off, &last_line);
            if (nl >= first_len and parseClassicEntryLine(last_line[0..first_len], 0) != null) {
                return .{ .stride = first_len, .next_offset = end_off };
            }
        }
    }

    var cur = entries_off;
    var remaining: u32 = count;
    var win: [2048]u8 = undefined;
    while (remaining > 0) {
        const got = hook.readAt(cur, &win);
        if (got == 0) return error.InvalidXref;
        var lex = fw_pdf.lexer.Lexer.init(win[0..got]);
        var parsed_any = false;
        while (remaining > 0) {
            const saved = lex.pos;
            if (cur + got < hook.file_size and got - lex.pos < 32) break;
            _ = lex.nextToken() catch break;
            _ = lex.nextToken() catch {
                lex.pos = saved;
                break;
            };
            const flag = lex.nextToken() catch {
                lex.pos = saved;
                break;
            };
            if (flag != .keyword or (flag.keyword.len != 1 or (flag.keyword[0] != 'n' and flag.keyword[0] != 'f'))) {
                return error.InvalidXref;
            }
            remaining -= 1;
            parsed_any = true;
        }
        if (!parsed_any) return error.InvalidXref;
        cur += lex.pos;
    }
    return .{ .stride = 0, .next_offset = cur };
}

fn measureFixedEntryStride(line: []const u8) u8 {
    if (line.len < 19) return 0;
    if (parseClassicEntryLine(line[0..18], 0) == null) return 0;
    if (line.len >= 20) {
        const b18 = line[18];
        const b19 = line[19];
        if ((b18 == ' ' and (b19 == '\n' or b19 == '\r')) or (b18 == '\r' and b19 == '\n')) {
            return 20;
        }
    }
    if (line[18] == '\n' or line[18] == '\r') return 19;
    return 0;
}

fn parseClassicEntryLine(line: []const u8, obj_num: u32) ?fw_pdf.XrefEntry {
    if (line.len < 18) return null;
    if (line[10] != ' ' or line[16] != ' ') return null;
    var off: u64 = 0;
    for (line[0..10]) |c| {
        if (c < '0' or c > '9') return null;
        off = off * 10 + (c - '0');
    }
    var gen: u32 = 0;
    for (line[11..16]) |c| {
        if (c < '0' or c > '9') return null;
        gen = gen * 10 + (c - '0');
    }
    if (gen > 65535) return null;
    const kind: fw_pdf.xref.EntryKind = switch (line[17]) {
        'n' => .in_use,
        'f' => .free,
        else => return null,
    };
    return .{
        .obj_num = obj_num,
        .kind = kind,
        .offset_or_stm = off,
        .gen_or_index = @intCast(gen),
    };
}

fn lookupInClassicSection(
    hook: BlockReadHook,
    sec: ClassicSection,
    obj_num: u32,
) PdfError!?fw_pdf.XrefEntry {
    const idx: u64 = obj_num - sec.first_obj;
    if (sec.stride != 0) {
        var line: [20]u8 = undefined;
        const n = hook.readAt(sec.data_offset + idx * sec.stride, line[0..sec.stride]);
        if (n >= 18) {
            if (parseClassicEntryLine(line[0..n], obj_num)) |ent| return ent;
        }
    }

    var cur = sec.data_offset;
    var rem: u32 = obj_num - sec.first_obj;
    var win: [2048]u8 = undefined;
    while (true) {
        const got = hook.readAt(cur, &win);
        if (got == 0) return error.InvalidXref;
        var lex = fw_pdf.lexer.Lexer.init(win[0..got]);
        var advanced = false;
        while (true) {
            const saved = lex.pos;
            if (cur + got < hook.file_size and got - lex.pos < 32) break;
            const off_tok = lex.nextToken() catch break;
            const gen_tok = lex.nextToken() catch {
                lex.pos = saved;
                break;
            };
            const flag_tok = lex.nextToken() catch {
                lex.pos = saved;
                break;
            };
            advanced = true;
            if (rem == 0) {
                const ent_off: u64 = switch (off_tok) {
                    .integer => |v| if (v >= 0) @intCast(v) else return error.InvalidXref,
                    else => return error.InvalidXref,
                };
                const ent_gen: u16 = switch (gen_tok) {
                    .integer => |v| if (v >= 0 and v <= 65535) @intCast(v) else return error.InvalidXref,
                    else => return error.InvalidXref,
                };
                const kind: fw_pdf.xref.EntryKind = switch (flag_tok) {
                    .keyword => |k| if (std.mem.eql(u8, k, "n"))
                        .in_use
                    else if (std.mem.eql(u8, k, "f"))
                        .free
                    else
                        return error.InvalidXref,
                    else => return error.InvalidXref,
                };
                return .{
                    .obj_num = obj_num,
                    .kind = kind,
                    .offset_or_stm = ent_off,
                    .gen_or_index = ent_gen,
                };
            }
            rem -= 1;
        }
        if (!advanced) return error.InvalidXref;
        cur += lex.pos;
    }
}

fn lookupInXrefStream(
    hook: BlockReadHook,
    desc: *const XrefStreamDesc,
    obj_num: u32,
    row_idx: usize,
    scratch: []u8,
) PdfError!?fw_pdf.XrefEntry {
    if (scratch.len < 512) return error.BufferTooSmall;
    const raw_cap = @min(scratch.len / 3, 32 * 1024);
    const raw_buf = scratch[0..raw_cap];
    const work_buf = scratch[raw_cap..];
    const n = hook.readAt(desc.stream_offset, raw_buf);
    if (n < 16) return error.InvalidXref;
    const obj = try fw_pdf.lexer.parseIndirectObject(raw_buf[0..n], 0);
    const stm = switch (obj.value) {
        .stream => |s| s,
        else => return error.InvalidXref,
    };
    const half = work_buf.len / 2;
    const decoded = try fw_pdf.filters.decodeStreamChain(stm.raw_data, stm.dict_bytes, work_buf[0..half], work_buf[half..]);
    const w = desc.w;
    const row_size: usize = @as(usize, w[0]) + w[1] + w[2];
    const pos = std.math.mul(usize, row_idx, row_size) catch return error.InvalidXref;
    if (pos + row_size > decoded.len) return error.InvalidXref;

    const f1: u64 = if (w[0] == 0) 1 else readBeUint(decoded[pos .. pos + w[0]]);
    const f2: u64 = if (w[1] == 0) 0 else readBeUint(decoded[pos + w[0] .. pos + w[0] + w[1]]);
    const f3: u64 = if (w[2] == 0) 0 else readBeUint(decoded[pos + w[0] + w[1] .. pos + row_size]);
    const kind: fw_pdf.xref.EntryKind = switch (f1) {
        0 => .free,
        1 => .in_use,
        2 => .compressed,
        else => return null,
    };
    if (f3 > std.math.maxInt(u16)) return error.InvalidXref;
    return .{
        .obj_num = obj_num,
        .kind = kind,
        .offset_or_stm = f2,
        .gen_or_index = @intCast(f3),
    };
}

fn readBeUint(bytes: []const u8) u64 {
    var acc: u64 = 0;
    for (bytes) |b| acc = (acc << 8) | b;
    return acc;
}

test "PagedXrefIndex indexes >65,536 objects in a virtual >3.5 MiB PDF with O(1) RAM and minimal reads" {
    const VirtualBigXref = struct {
        const obj_count: u32 = 70_000;
        const header = "%PDF-1.7\n";
        const xref_off: u64 = 2_500_000;
        const sub_hdr = "xref\n0 70000\n";
        const entries_off: u64 = xref_off + sub_hdr.len;
        const trailer_off: u64 = entries_off + @as(u64, obj_count) * 20;
        const trailer = "trailer\n<< /Size 70000 /Root 1 0 R /Info 69999 0 R >>\nstartxref\n2500000\n%%EOF\n";
        const total_size: u64 = trailer_off + trailer.len;

        bytes_read: u64 = 0,
        read_calls: u64 = 0,

        fn readAt(raw: ?*anyopaque, offset: u64, dst: []u8) usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.read_calls += 1;
            if (offset >= total_size) return 0;
            const take: usize = @intCast(@min(@as(u64, dst.len), total_size - offset));
            @memset(dst[0..take], ' ');
            var i: usize = 0;
            while (i < take) : (i += 1) {
                const pos = offset + i;
                if (pos < header.len) {
                    dst[i] = header[@intCast(pos)];
                } else if (pos >= xref_off and pos < entries_off) {
                    dst[i] = sub_hdr[@intCast(pos - xref_off)];
                } else if (pos >= entries_off and pos < trailer_off) {
                    const rel = pos - entries_off;
                    const entry_idx = rel / 20;
                    const col: usize = @intCast(rel % 20);
                    var line_buf: [20]u8 = undefined;
                    if (entry_idx == 0) {
                        @memcpy(&line_buf, "0000000000 65535 f \n");
                    } else {
                        const fake_off: u64 = 100 + entry_idx * 32;
                        _ = std.fmt.bufPrint(&line_buf, "{d:0>10} 00000 n \n", .{fake_off}) catch unreachable;
                    }
                    dst[i] = line_buf[col];
                } else if (pos >= trailer_off and pos < total_size) {
                    dst[i] = trailer[@intCast(pos - trailer_off)];
                }
            }
            self.bytes_read += take;
            return take;
        }
    };

    var src = VirtualBigXref{};
    const hook = BlockReadHook{
        .ctx = &src,
        .file_size = VirtualBigXref.total_size,
        .read_at = VirtualBigXref.readAt,
    };
    try std.testing.expect(hook.file_size > 3_500_000);

    var scratch: [8192]u8 = undefined;
    var index = try PagedXrefIndex.open(hook, &scratch);
    try std.testing.expectEqual(@as(u64, 70_000), index.total_entries);
    try std.testing.expectEqual(@as(u32, 69_999), index.max_obj_num);
    try std.testing.expectEqual(@as(u32, 1), index.root_ref.?.num);
    try std.testing.expectEqual(@as(u32, 69_999), index.info_ref.?.num);
    try std.testing.expect(src.bytes_read < 16 * 1024);

    const e1 = (try index.findEntry(hook, 1, &scratch)).?;
    try std.testing.expectEqual(@as(u64, 132), e1.offset_or_stm);
    const e1025 = (try index.findEntry(hook, 1025, &scratch)).?;
    try std.testing.expectEqual(@as(u64, 100 + 1025 * 32), e1025.offset_or_stm);
    const e65537 = (try index.findEntry(hook, 65537, &scratch)).?;
    try std.testing.expectEqual(@as(u64, 100 + 65537 * 32), e65537.offset_or_stm);
    const e69999 = (try index.findEntry(hook, 69999, &scratch)).?;
    try std.testing.expectEqual(@as(u64, 100 + 69999 * 32), e69999.offset_or_stm);

    const calls_before = src.read_calls;
    const e65537_cached = (try index.findEntry(hook, 65537, &scratch)).?;
    try std.testing.expectEqual(e65537.offset_or_stm, e65537_cached.offset_or_stm);
    try std.testing.expectEqual(calls_before, src.read_calls);
}

test "PagedXrefIndex handles PDF 1.5 XRef streams, /Prev chains, and explicit /Encrypt detection" {
    var buf: [2048]u8 = undefined;
    var pos: usize = 0;
    const put = struct {
        fn f(dst: []u8, c: *usize, s: []const u8) void {
            @memcpy(dst[c.* .. c.* + s.len], s);
            c.* += s.len;
        }
    }.f;

    put(&buf, &pos, "%PDF-1.7\n");
    const off1 = pos;
    put(&buf, &pos, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
    const off2 = pos;
    put(&buf, &pos, "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n");
    const off3 = pos;
    put(&buf, &pos, "3 0 obj\n<< /Filter /Standard /V 2 /R 3 >>\nendobj\n");

    const xref1 = pos;
    const x1 = try std.fmt.bufPrint(
        buf[pos..],
        "xref\n0 4\n0000000000 65535 f \n{d:0>10} 00000 n \n{d:0>10} 00000 n \n{d:0>10} 00000 n \ntrailer\n<< /Size 4 /Root 1 0 R /Encrypt 3 0 R >>\nstartxref\n{d}\n%%EOF\n",
        .{ off1, off2, off3, xref1 },
    );
    pos += x1.len;

    const off2_new = pos;
    put(&buf, &pos, "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n");
    const xref2 = pos;
    var row: [4]u8 = undefined;
    row[0] = 1;
    std.mem.writeInt(u16, row[1..3], @intCast(off2_new), .big);
    row[3] = 0;
    const hdr2 = try std.fmt.bufPrint(
        buf[pos..],
        "4 0 obj\n<< /Type /XRef /Size 5 /W [1 2 1] /Index [2 1] /Prev {d} /Root 1 0 R /Encrypt 3 0 R /Length 4 >>\nstream\n",
        .{xref1},
    );
    pos += hdr2.len;
    @memcpy(buf[pos .. pos + 4], &row);
    pos += 4;
    const tail2 = try std.fmt.bufPrint(buf[pos..], "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{xref2});
    pos += tail2.len;

    var slice_src = SliceBlockSource.init(buf[0..pos]);
    const hook = slice_src.hook();
    var scratch: [4096]u8 = undefined;
    var idx = try PagedXrefIndex.open(hook, &scratch);
    try std.testing.expect(idx.has_encrypt);
    try std.testing.expectEqual(@as(u32, 3), idx.encrypt_ref.?.num);
    try std.testing.expectEqual(@as(u8, 2), idx.update_count);
    try std.testing.expect(detectTrailerEncrypt(buf[0..pos]));

    const e2 = (try idx.findEntry(hook, 2, &scratch)).?;
    try std.testing.expectEqual(@as(u64, off2_new), e2.offset_or_stm);
    const e1 = (try idx.findEntry(hook, 1, &scratch)).?;
    try std.testing.expectEqual(@as(u64, off1), e1.offset_or_stm);
}
