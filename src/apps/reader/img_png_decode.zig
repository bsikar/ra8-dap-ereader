//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming PNG decoder supporting 1/2/4/8/16-bit depth, Grayscale,
//! RGB, Indexed Palette (`PLTE` + `tRNS`), Gray+Alpha, RGBA, and Adam7
//! interlacing. Uses a compact streaming RFC 1951/1950 zlib inflater with a
//! 32 KiB ring window and 2-row scanline ring buffer so tall webtoon strips
//! (e.g. 800x30,000+ RGB PNG) decode in ~42 KiB scratch with zero OOM.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const cbz_decoder = @import("cbz_decoder.zig");
const scaler = @import("img_stream_scaler.zig");

pub const DecodeError = cbz_decoder.DecodeError;
pub const DecodeOptions = cbz_decoder.DecodeOptions;
pub const ImageInfo = cbz_decoder.ImageInfo;
pub const Gray8Image = cbz_decoder.Gray8Image;

pub const PNG_SIG = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' };

pub const PngHeader = struct {
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: u8,
    interlace: u8,
    channels: u8,
    filter_bpp: u8,
};

const PngAncillary = struct {
    has_plte: bool = false,
    plte_len: u16 = 0,
    plte_luma: [256]u8 = @splat(0),
    has_trns_gray: bool = false,
    trns_gray: u16 = 0,
    has_trns_rgb: bool = false,
    trns_r: u16 = 0,
    trns_g: u16 = 0,
    trns_b: u16 = 0,
};

inline fn readU16Be(bytes: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, bytes[off..][0..2], .big);
}

inline fn readU32Be(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .big);
}

noinline fn rgbToLuma(r: u8, g: u8, b: u8) u8 {
    return @intCast((@as(u32, r) * 77 + @as(u32, g) * 150 + @as(u32, b) * 29 + 128) >> 8);
}

noinline fn blendOverWhite(luma: u8, alpha: u8) u8 {
    if (alpha == 255) return luma;
    if (alpha == 0) return 255;
    return @intCast((@as(u16, luma) * alpha + 255 * @as(u16, 255 - alpha) + 127) / 255);
}

inline fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const p: i32 = @as(i32, a) + @as(i32, b) - @as(i32, c);
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

pub fn scanlinePayloadBytes(width: u32, bit_depth: u8, channels: u8) usize {
    const bits: u32 = width * @as(u32, bit_depth) * @as(u32, channels);
    return (bits + 7) >> 3;
}

pub noinline fn parsePngHeader(bytes: []const u8) DecodeError!PngHeader {
    if (bytes.len < 33) return error.TruncatedInput;
    if (!std.mem.eql(u8, bytes[0..8], &PNG_SIG)) return error.InvalidPng;
    if (readU32Be(bytes, 8) != 13 or !std.mem.eql(u8, bytes[12..16], "IHDR")) return error.InvalidPng;
    if (std.hash.Crc32.hash(bytes[12..29]) != readU32Be(bytes, 29)) return error.InvalidPng;

    const w = readU32Be(bytes, 16);
    const h = readU32Be(bytes, 20);
    if (w == 0 or h == 0) return error.InvalidPng;
    if (w > cbz_decoder.max_image_width or h > cbz_decoder.max_image_height) return error.InvalidDimensions;

    const bit_depth = bytes[24];
    const color_type = bytes[25];
    if (bytes[26] != 0 or bytes[27] != 0) return error.InvalidPng;
    const interlace = bytes[28];
    if (interlace != 0 and interlace != 1) return error.InvalidPng;

    const ct_ch = [7]u8{ 1, 0, 3, 1, 2, 0, 4 };
    const ct_bd_mask = [7]u8{ 0x1F, 0, 0x18, 0x0F, 0x18, 0, 0x18 };
    if (color_type >= 7 or ct_ch[color_type] == 0) return error.UnsupportedColorSpace;
    const bd_bit: u8 = switch (bit_depth) {
        1 => 1,
        2 => 2,
        4 => 4,
        8 => 8,
        16 => 16,
        else => return error.UnsupportedBitDepth,
    };
    if ((ct_bd_mask[color_type] & bd_bit) == 0) return error.UnsupportedBitDepth;
    const channels = ct_ch[color_type];

    const filter_bpp: u8 = @intCast(@max((@as(u16, channels) * @as(u16, bit_depth) + 7) >> 3, 1));
    return .{
        .width = w,
        .height = h,
        .bit_depth = bit_depth,
        .color_type = color_type,
        .interlace = interlace,
        .channels = channels,
        .filter_bpp = filter_bpp,
    };
}

pub fn headerToImageInfo(hdr: PngHeader) ImageInfo {
    return .{
        .format = .png,
        .width = @intCast(@min(hdr.width, std.math.maxInt(u16))),
        .height = @intCast(@min(hdr.height, std.math.maxInt(u16))),
        .components = hdr.channels,
        .full_width = hdr.width,
        .full_height = hdr.height,
    };
}

// --- Compact Streaming RFC 1951 / 1950 Zlib Inflater (Zero std.compress.flate bloat!) ---

const HuffTable = struct {
    counts: [16]u16 = @splat(0),
    symbols: [288]u16 = @splat(0),

    noinline fn build(self: *HuffTable, lens: []const u8) DecodeError!void {
        const total = try scaler.buildCanonicalHuff(lens, &self.counts, &self.symbols, true);
        if (total == 0) return error.InvalidDeflate;
    }

    noinline fn decode(self: *const HuffTable, zs: *ZlibStream) u16 {
        if (zs.err != null) return 0;
        var code: i32 = 0;
        var first: i32 = 0;
        var index: usize = 0;
        for (1..16) |len| {
            code = (code << 1) | @as(i32, @intCast(zs.readBits(1)));
            const count: i32 = self.counts[len];
            if (code - count < first) return self.symbols[index + @as(usize, @intCast(code - first))];
            index += @as(usize, @intCast(count));
            first = (first + count) << 1;
        }
        if (zs.err == null) zs.err = error.InvalidDeflate;
        return 0;
    }
};

const cl_order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

const ZlibStream = struct {
    png_bytes: []const u8,
    chunk_pos: usize = 8,
    idat_cur: usize = 0,
    idat_end: usize = 0,
    bit_buf: u32 = 0,
    bit_cnt: u6 = 0,
    win: []u8,
    win_pos: usize = 0,
    total_out: usize = 0,
    adler_s1: u32 = 1,
    adler_s2: u32 = 0,
    err: ?DecodeError = null,
    state: enum(u8) { block_hdr, stored, huff, match, done } = .block_hdr,
    bfinal: bool = false,
    stored_rem: u16 = 0,
    match_rem: u16 = 0,
    match_dist: u16 = 0,
    lit_huff: HuffTable = .{},
    dist_huff: HuffTable = .{},

    noinline fn initInto(self: *ZlibStream, png_bytes: []const u8, win: []u8) DecodeError!void {
        @memset(std.mem.asBytes(self), 0);
        self.png_bytes = png_bytes;
        self.chunk_pos = 8;
        self.win = win;
        self.adler_s1 = 1;
        const cmf = self.nextIdatByte();
        const flg = self.nextIdatByte();
        if (self.err) |e| return e;
        if ((cmf & 0x0F) != 8 or (cmf >> 4) > 7 or (flg & 0x20) != 0) return error.InvalidDeflate;
        if ((@as(u16, cmf) * 256 + flg) % 31 != 0) return error.InvalidDeflate;
    }

    fn nextIdatByte(self: *ZlibStream) u8 {
        if (self.err != null) return 0;
        while (self.idat_cur >= self.idat_end) {
            const ch = nextPngChunk(self.png_bytes, &self.chunk_pos) orelse {
                self.err = error.TruncatedInput;
                return 0;
            };
            if (ch.tag == 0x4945_4E44) {
                self.err = error.TruncatedInput;
                return 0;
            }
            if (ch.tag == 0x4944_4154 and ch.d_end > ch.d_start) {
                self.idat_cur = ch.d_start;
                self.idat_end = ch.d_end;
            }
        }
        const b = self.png_bytes[self.idat_cur];
        self.idat_cur += 1;
        return b;
    }

    noinline fn readBits(self: *ZlibStream, n: u5) u32 {
        if (n == 0 or self.err != null) return 0;
        while (self.bit_cnt < n) {
            const b = self.nextIdatByte();
            if (self.err != null) return 0;
            self.bit_buf |= @as(u32, b) << @as(u5, @intCast(self.bit_cnt));
            self.bit_cnt += 8;
        }
        const v = self.bit_buf & ((@as(u32, 1) << n) - 1);
        self.bit_buf >>= n;
        self.bit_cnt -= n;
        return v;
    }

    fn alignByte(self: *ZlibStream) void {
        const drop: u5 = @intCast(self.bit_cnt & 7);
        self.bit_buf >>= drop;
        self.bit_cnt -= drop;
    }

    noinline fn emitByte(self: *ZlibStream, b: u8, out: []u8, out_pos: *usize) void {
        out[out_pos.*] = b;
        out_pos.* += 1;
        if (self.win.len > 0) {
            self.win[self.win_pos] = b;
            self.win_pos += 1;
            if (self.win_pos == self.win.len) self.win_pos = 0;
        }
        self.total_out += 1;
        self.adler_s1 = (self.adler_s1 + b) % 65521;
        self.adler_s2 = (self.adler_s2 + self.adler_s1) % 65521;
    }

    noinline fn startNextBlock(self: *ZlibStream) DecodeError!void {
        self.bfinal = self.readBits(1) == 1;
        const btype = self.readBits(2);
        if (self.err) |e| return e;
        switch (btype) {
            0 => {
                self.alignByte();
                const len: u16 = @intCast(self.readBits(16));
                const nlen: u16 = @intCast(self.readBits(16));
                if (self.err) |e| return e;
                if (len != ~nlen) return error.InvalidDeflate;
                self.stored_rem = len;
                self.state = if (len > 0) .stored else if (self.bfinal) .done else .block_hdr;
            },
            1 => {
                var ll: [288]u8 = undefined;
                for (0..288) |k| ll[k] = if (k < 144 or k >= 280) 8 else if (k < 256) 9 else 7;
                var dl: [32]u8 = @splat(5);
                try self.lit_huff.build(&ll);
                try self.dist_huff.build(&dl);
                self.state = .huff;
            },
            2 => {
                const hlit: usize = self.readBits(5) + 257;
                const hdist: usize = self.readBits(5) + 1;
                const hclen: usize = self.readBits(4) + 4;
                if (hlit > 286 or hdist > 30) return error.InvalidDeflate;
                var cl_lens: [19]u8 = @splat(0);
                for (0..hclen) |i| cl_lens[cl_order[i]] = @intCast(self.readBits(3));
                if (self.err) |e| return e;
                var cl_huff: HuffTable = undefined;
                try cl_huff.build(&cl_lens);
                var all_lens: [316]u8 = @splat(0);
                var i: usize = 0;
                const total = hlit + hdist;
                while (i < total) {
                    const sym = cl_huff.decode(self);
                    if (self.err) |e| return e;
                    if (sym < 16) {
                        all_lens[i] = @intCast(sym);
                        i += 1;
                    } else {
                        if (sym > 18) return error.InvalidDeflate;
                        const rep: usize = ([3]u8{ 3, 3, 11 })[sym - 16] + self.readBits(([3]u5{ 2, 3, 7 })[sym - 16]);
                        if (self.err) |e| return e;
                        if ((sym == 16 and i == 0) or i + rep > total) return error.InvalidDeflate;
                        @memset(all_lens[i .. i + rep], if (sym == 16) all_lens[i - 1] else 0);
                        i += rep;
                    }
                }
                try self.lit_huff.build(all_lens[0..hlit]);
                try self.dist_huff.build(all_lens[hlit..total]);
                self.state = .huff;
            },
            else => return error.InvalidDeflate,
        }
    }

    noinline fn readExact(self: *ZlibStream, out: []u8) DecodeError!void {
        var pos: usize = 0;
        while (pos < out.len) {
            switch (self.state) {
                .done => return error.InvalidPng,
                .block_hdr => try self.startNextBlock(),
                .stored => {
                    while (pos < out.len and self.stored_rem > 0) {
                        const b: u8 = @intCast(self.readBits(8));
                        if (self.err) |e| return e;
                        self.emitByte(b, out, &pos);
                        self.stored_rem -= 1;
                    }
                    if (self.stored_rem == 0) self.state = if (self.bfinal) .done else .block_hdr;
                },
                .match => {
                    if (self.match_dist == 0 or self.match_dist > self.total_out or self.match_dist > self.win.len) {
                        return error.InvalidDeflate;
                    }
                    while (pos < out.len and self.match_rem > 0) {
                        const src_idx = if (self.win_pos >= self.match_dist)
                            self.win_pos - self.match_dist
                        else
                            self.win.len - (self.match_dist - self.win_pos);
                        self.emitByte(self.win[src_idx], out, &pos);
                        self.match_rem -= 1;
                    }
                    if (self.match_rem == 0) self.state = .huff;
                },
                .huff => {
                    const sym = self.lit_huff.decode(self);
                    if (self.err) |e| return e;
                    if (sym < 256) {
                        self.emitByte(@intCast(sym), out, &pos);
                    } else if (sym == 256) {
                        self.state = if (self.bfinal) .done else .block_hdr;
                    } else if (sym <= 285) {
                        const li = sym - 257;
                        const mlen: u16 = if (li == 28) 258 else if (li < 8) li + 3 else blk: {
                            const ex: u5 = @intCast((li - 4) >> 2);
                            break :blk ((4 + (li & 3)) << @intCast(ex)) + 3 + @as(u16, @intCast(self.readBits(ex)));
                        };
                        const dsym = self.dist_huff.decode(self);
                        if (dsym >= 30) return error.InvalidDeflate;
                        const dist: u16 = if (dsym < 4) dsym + 1 else blk: {
                            const ex: u5 = @intCast((dsym - 2) >> 1);
                            break :blk ((2 + (dsym & 1)) << @intCast(ex)) + 1 + @as(u16, @intCast(self.readBits(ex)));
                        };
                        if (self.err) |e| return e;
                        self.match_rem = mlen;
                        self.match_dist = dist;
                        self.state = .match;
                    } else {
                        return error.InvalidDeflate;
                    }
                },
            }
        }
    }

    fn finishAndVerifyAdler(self: *ZlibStream) DecodeError!void {
        while (self.state != .done) {
            if (self.state == .block_hdr) {
                try self.startNextBlock();
            } else if (self.state == .huff) {
                const s2 = self.lit_huff.decode(self);
                if (self.err) |e| return e;
                if (s2 != 256) return error.InvalidPng;
                self.state = if (self.bfinal) .done else .block_hdr;
            } else return error.InvalidPng;
        }
        self.alignByte();
        var tr: [4]u8 = undefined;
        for (0..4) |i| tr[i] = @intCast(self.readBits(8));
        if (self.err) |e| return e;
        if (readU32Be(&tr, 0) != ((self.adler_s2 << 16) | self.adler_s1)) return error.InvalidDeflate;
    }
};

const PngChunkSpan = struct { tag: u32, d_start: usize, d_end: usize };

noinline fn nextPngChunk(bytes: []const u8, pos: *usize) ?PngChunkSpan {
    if (pos.* + 12 > bytes.len) return null;
    const len: usize = readU32Be(bytes, pos.*);
    const d0 = pos.* + 8;
    if (len > bytes.len - d0 or bytes.len - d0 - len < 4) return null;
    const tag = readU32Be(bytes, pos.* + 4);
    pos.* = d0 + len + 4;
    return .{ .tag = tag, .d_start = d0, .d_end = d0 + len };
}

noinline fn scanPngChunks(bytes: []const u8, hdr: PngHeader, anc: *PngAncillary) DecodeError!void {
    @memset(std.mem.asBytes(anc), 0);
    var pos: usize = 8;
    var saw_idat = false;
    var saw_iend = false;

    while (pos + 12 <= bytes.len) {
        const ch = nextPngChunk(bytes, &pos) orelse return error.TruncatedInput;
        const data = bytes[ch.d_start..ch.d_end];
        if (ch.tag == 0x4944_4154 or ch.tag == 0x4945_4E44 or ch.tag == 0x504C_5445 or ch.tag == 0x7452_4E53) {
            if (std.hash.Crc32.hash(bytes[ch.d_start - 4 .. ch.d_end]) != readU32Be(bytes, ch.d_end)) return error.InvalidPng;
        }
        switch (ch.tag) {
            0x504C_5445 => {
                if (data.len == 0 or (data.len % 3) != 0 or data.len > 256 * 3) return error.InvalidPng;
                const n_ent = data.len / 3;
                anc.has_plte = true;
                anc.plte_len = @intCast(n_ent);
                for (0..n_ent) |i| anc.plte_luma[i] = rgbToLuma(data[i * 3], data[i * 3 + 1], data[i * 3 + 2]);
            },
            0x7452_4E53 => {
                if (hdr.color_type == 3) {
                    if (!anc.has_plte or data.len > anc.plte_len) return error.InvalidPng;
                    for (data, 0..) |a, i| anc.plte_luma[i] = blendOverWhite(anc.plte_luma[i], a);
                } else if (hdr.color_type == 0) {
                    if (data.len != 2) return error.InvalidPng;
                    anc.has_trns_gray = true;
                    anc.trns_gray = readU16Be(data, 0);
                } else if (hdr.color_type == 2) {
                    if (data.len != 6) return error.InvalidPng;
                    anc.has_trns_rgb = true;
                    anc.trns_r = readU16Be(data, 0);
                    anc.trns_g = readU16Be(data, 2);
                    anc.trns_b = readU16Be(data, 4);
                }
            },
            0x4944_4154 => saw_idat = true,
            0x4945_4E44 => {
                saw_iend = true;
                break;
            },
            else => {},
        }
    }

    if (!saw_idat or !saw_iend) return error.TruncatedInput;
    if (hdr.color_type == 3 and !anc.has_plte) return error.InvalidPng;
}

noinline fn unfilterRow(filter_type: u8, cur: []u8, prev: []const u8, has_prev: bool, bpp: usize) DecodeError!void {
    if (filter_type == 0) return;
    if (filter_type > 4) return error.InvalidPng;
    for (0..cur.len) |i| {
        const l: u8 = if (i >= bpp) cur[i - bpp] else 0;
        const u: u8 = if (has_prev) prev[i] else 0;
        const ul: u8 = if (has_prev and i >= bpp) prev[i - bpp] else 0;
        const pred: u8 = switch (filter_type) {
            1 => l,
            2 => u,
            3 => @intCast((@as(u16, l) + @as(u16, u)) >> 1),
            else => paethPredictor(l, u, ul),
        };
        cur[i] +%= pred;
    }
}

noinline fn extractSubByteSample(row: []const u8, x: usize, bit_depth: u8) u8 {
    return switch (bit_depth) {
        1 => (row[x >> 3] >> @as(u3, @intCast(7 - (x & 7)))) & 1,
        2 => (row[x >> 2] >> @as(u3, @intCast((3 - (x & 3)) * 2))) & 3,
        4 => (row[x >> 1] >> @as(u3, @intCast((1 - (x & 1)) * 4))) & 0x0F,
        else => row[x],
    };
}

noinline fn convertRowToLuma(hdr: PngHeader, anc: *const PngAncillary, width: usize, raw: []const u8, dst_luma: []u8) DecodeError!void {
    const is16 = (hdr.bit_depth == 16);
    const c_off: usize = if (is16) 2 else 1;
    const step: usize = @as(usize, hdr.channels) * c_off;
    const g_scale: u8 = switch (hdr.bit_depth) {
        1 => 255,
        2 => 85,
        4 => 17,
        else => 1,
    };
    for (0..width) |x| {
        const base = x * step;
        dst_luma[x] = switch (hdr.color_type) {
            0 => blk: {
                const s16: u16 = if (is16) readU16Be(raw, base) else extractSubByteSample(raw, x, hdr.bit_depth);
                break :blk if (anc.has_trns_gray and s16 == anc.trns_gray) 255 else if (is16) raw[base] else @as(u8, @intCast(s16)) * g_scale;
            },
            2 => blk: {
                if (anc.has_trns_rgb) {
                    const r16: u16 = if (is16) readU16Be(raw, base) else raw[base];
                    const g16: u16 = if (is16) readU16Be(raw, base + 2) else raw[base + 1];
                    const b16: u16 = if (is16) readU16Be(raw, base + 4) else raw[base + 2];
                    if (r16 == anc.trns_r and g16 == anc.trns_g and b16 == anc.trns_b) break :blk 255;
                }
                break :blk rgbToLuma(raw[base], raw[base + c_off], raw[base + c_off * 2]);
            },
            3 => blk: {
                const idx = extractSubByteSample(raw, x, hdr.bit_depth);
                if (idx >= anc.plte_len) return error.InvalidPng;
                break :blk anc.plte_luma[idx];
            },
            4 => blendOverWhite(raw[base], raw[base + c_off]),
            6 => blendOverWhite(rgbToLuma(raw[base], raw[base + c_off], raw[base + c_off * 2]), raw[base + c_off * 3]),
            else => return error.UnsupportedColorSpace,
        };
    }
}

const adam7_x0 = [8]u8{ 0, 4, 0, 2, 0, 1, 0, 0 };
const adam7_y0 = [8]u8{ 0, 0, 4, 0, 2, 0, 1, 0 };
const adam7_xs = [8]u8{ 8, 8, 4, 4, 2, 2, 1, 1 };
const adam7_ys = [8]u8{ 8, 4, 4, 2, 2, 1, 1, 1 };

fn adam7PassDim(full: u32, start: u32, step: u32) u32 {
    if (full <= start) return 0;
    return (full - start + step - 1) / step;
}

noinline fn decodePngCore(
    bytes: []const u8,
    hdr: PngHeader,
    anc: *const PngAncillary,
    work_buf: []u8,
    sink_opt: ?*scaler.StreamingViewportSink,
    gray8_dst: ?[]u8,
) DecodeError!void {
    const max_rb = scanlinePayloadBytes(hdr.width, hdr.bit_depth, hdr.channels);
    const w_usize: usize = @intCast(hdr.width);
    const row_stride = 1 + max_rb;
    const need_luma: usize = if (sink_opt != null or hdr.interlace == 1) w_usize else 0;
    const row_ring_bytes = 2 * row_stride + need_luma;
    if (work_buf.len < row_ring_bytes) return error.BufferTooSmall;

    const win_len = @min(work_buf.len - row_ring_bytes, 32768);
    if (win_len < 32768 and hdr.height *| @as(u32, @intCast(row_stride)) > win_len) return error.BufferTooSmall;

    const row_a = work_buf[0..row_stride];
    const row_b = work_buf[row_stride .. 2 * row_stride];
    const luma_buf = work_buf[2 * row_stride .. row_ring_bytes];
    var zs: ZlibStream = undefined;
    try zs.initInto(bytes, work_buf[row_ring_bytes .. row_ring_bytes + win_len]);

    const p_start: usize = if (hdr.interlace == 1) 0 else 7;
    const p_end: usize = if (hdr.interlace == 1) 7 else 8;
    var stopped_early = false;
    for (p_start..p_end) |p| {
        const pw = adam7PassDim(hdr.width, adam7_x0[p], adam7_xs[p]);
        const ph = adam7PassDim(hdr.height, adam7_y0[p], adam7_ys[p]);
        if (pw == 0 or ph == 0) continue;
        const stride = 1 + scanlinePayloadBytes(pw, hdr.bit_depth, hdr.channels);
        var py: u32 = 0;
        while (py < ph) : (py += 1) {
            const cur_full = if ((py & 1) == 0) row_a[0..stride] else row_b[0..stride];
            const prev_full = if ((py & 1) == 0) row_b[0..stride] else row_a[0..stride];
            try zs.readExact(cur_full);
            try unfilterRow(cur_full[0], cur_full[1..], prev_full[1..], py > 0, hdr.filter_bpp);
            const sy = adam7_y0[p] + py * adam7_ys[p];
            if (hdr.interlace == 0) {
                if (sink_opt) |s| {
                    if (sy >= s.minSrcY()) {
                        try convertRowToLuma(hdr, anc, w_usize, cur_full[1..], luma_buf);
                        if (s.pushRow(sy, luma_buf)) {
                            stopped_early = true;
                            break;
                        }
                    }
                } else if (builtin.os.tag != .freestanding) {
                    if (gray8_dst) |g| try convertRowToLuma(hdr, anc, w_usize, cur_full[1..], g[@as(usize, sy) * w_usize ..][0..w_usize]);
                }
            } else {
                try convertRowToLuma(hdr, anc, pw, cur_full[1..], luma_buf[0..pw]);
                for (0..pw) |px| {
                    const sx = adam7_x0[p] + @as(u32, @intCast(px)) * adam7_xs[p];
                    if (sink_opt) |s| s.scatterPixel(sx, sy, luma_buf[px]) else if (builtin.os.tag != .freestanding) {
                        if (gray8_dst) |g| g[@as(usize, sy) * w_usize + @as(usize, sx)] = luma_buf[px];
                    }
                }
            }
        }
    }
    if (!stopped_early) try zs.finishAndVerifyAdler();
}

pub noinline fn decodePngToGray8(bytes: []const u8, dst_gray8: []u8, scratch: []u8) DecodeError!Gray8Image {
    const hdr = try parsePngHeader(bytes);
    if (hdr.width > std.math.maxInt(u16) or hdr.height > std.math.maxInt(u16)) return error.InvalidDimensions;
    var anc: PngAncillary = undefined;
    try scanPngChunks(bytes, hdr, &anc);
    const px_count: usize = @as(usize, hdr.width) * @as(usize, hdr.height);
    if (dst_gray8.len < px_count or scaler.slicesOverlap(bytes, scratch)) return error.BufferTooSmall;
    try decodePngCore(bytes, hdr, &anc, scratch, null, dst_gray8[0..px_count]);
    return .{ .width = @intCast(hdr.width), .height = @intCast(hdr.height), .pixels = dst_gray8[0..px_count] };
}

pub noinline fn decodePngToSink(bytes: []const u8, work_buf: []u8, sink: *scaler.StreamingViewportSink) DecodeError!void {
    const hdr = try parsePngHeader(bytes);
    var anc: PngAncillary = undefined;
    try scanPngChunks(bytes, hdr, &anc);
    try decodePngCore(bytes, hdr, &anc, work_buf, sink, null);
}

pub noinline fn decodePngToSurface(
    bytes: []const u8,
    dst: *ui_gfx.Surface,
    dst_rect: ui_gfx.Rect,
    gray8_scratch: []u8,
    decode_scratch: []u8,
    opts: DecodeOptions,
) DecodeError!ImageInfo {
    return cbz_decoder.decodeImageToGray4(bytes, dst, dst_rect, gray8_scratch, decode_scratch, opts);
}

fn testAppendChunk(out: *std.ArrayList(u8), alloc: std.mem.Allocator, ctype: *const [4]u8, payload: []const u8) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(payload.len), .big);
    try out.appendSlice(alloc, &len_be);
    try out.appendSlice(alloc, ctype);
    try out.appendSlice(alloc, payload);
    var crc = std.hash.Crc32.init();
    crc.update(ctype);
    crc.update(payload);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try out.appendSlice(alloc, &crc_be);
}

fn testWrapZlibStored(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var z: std.ArrayList(u8) = .empty;
    errdefer z.deinit(alloc);
    try z.appendSlice(alloc, &.{ 0x78, 0x01 });
    var off: usize = 0;
    while (off < raw.len or off == 0) {
        const chunk: usize = @min(raw.len - off, 65535);
        const last: u8 = if (off + chunk >= raw.len) 1 else 0;
        try z.append(alloc, last);
        const n: u16 = @intCast(chunk);
        const nlen: u16 = ~n;
        try z.appendSlice(alloc, &.{ @truncate(n), @truncate(n >> 8), @truncate(nlen), @truncate(nlen >> 8) });
        try z.appendSlice(alloc, raw[off .. off + chunk]);
        off += chunk;
        if (off >= raw.len) break;
    }
    var ad_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &ad_be, std.hash.Adler32.hash(raw), .big);
    try z.appendSlice(alloc, &ad_be);
    return z.toOwnedSlice(alloc);
}

fn testBuildPng(
    alloc: std.mem.Allocator,
    w: u32,
    h: u32,
    bit_depth: u8,
    color_type: u8,
    interlace: u8,
    plte: ?[]const u8,
    trns: ?[]const u8,
    raw_scanlines: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &PNG_SIG);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = bit_depth;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = interlace;
    try testAppendChunk(&out, alloc, "IHDR", &ihdr);
    if (plte) |p| try testAppendChunk(&out, alloc, "PLTE", p);
    if (trns) |t| try testAppendChunk(&out, alloc, "tRNS", t);
    const z = try testWrapZlibStored(alloc, raw_scanlines);
    defer alloc.free(z);
    try testAppendChunk(&out, alloc, "IDAT", z);
    try testAppendChunk(&out, alloc, "IEND", &.{});
    return out.toOwnedSlice(alloc);
}

test "RA8FW-2424: PNG 1-bit, 2-bit, 4-bit, 16-bit gray and PLTE+tRNS indexed palette decode" {
    const alloc = std.testing.allocator;
    var dst: [64]u8 = undefined;
    var scratch: [256]u8 = undefined;

    const png1 = try testBuildPng(alloc, 8, 1, 1, 0, 0, null, null, &.{ 0, 0b1010_0101 });
    defer alloc.free(png1);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 255, 0, 0, 255, 0, 255 }, (try decodePngToGray8(png1, &dst, &scratch)).pixels);

    const png2 = try testBuildPng(alloc, 4, 1, 2, 0, 0, null, null, &.{ 0, 0b00_01_10_11 });
    defer alloc.free(png2);
    try std.testing.expectEqualSlices(u8, &.{ 0, 85, 170, 255 }, (try decodePngToGray8(png2, &dst, &scratch)).pixels);

    const png4 = try testBuildPng(alloc, 4, 1, 4, 0, 0, null, null, &.{ 0, 0x0F, 0x5A });
    defer alloc.free(png4);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 85, 170 }, (try decodePngToGray8(png4, &dst, &scratch)).pixels);

    const png16 = try testBuildPng(alloc, 2, 1, 16, 0, 0, null, null, &.{ 0, 0x00, 0x10, 0xC8, 0xFF });
    defer alloc.free(png16);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xC8 }, (try decodePngToGray8(png16, &dst, &scratch)).pixels);

    const plte = [_]u8{ 0, 0, 0, 255, 0, 0, 0, 0, 0, 255, 255, 255 };
    const trns = [_]u8{ 0, 255, 128 };
    const png_p = try testBuildPng(alloc, 4, 1, 4, 3, 0, &plte, &trns, &.{ 0, 0x01, 0x23 });
    defer alloc.free(png_p);
    const img_p = try decodePngToGray8(png_p, &dst, &scratch);
    try std.testing.expectEqual(@as(u8, 255), img_p.pixels[0]);
    try std.testing.expectEqual(rgbToLuma(255, 0, 0), img_p.pixels[1]);
    try std.testing.expectEqual(blendOverWhite(0, 128), img_p.pixels[2]);
    try std.testing.expectEqual(@as(u8, 255), img_p.pixels[3]);
}

test "RA8FW-2424: Adam7 interlaced 8x8 grayscale PNG decodes all 7 passes accurately" {
    const alloc = std.testing.allocator;
    var expected: [64]u8 = undefined;
    for (0..8) |y| {
        for (0..8) |x| expected[y * 8 + x] = @intCast((y * 23 + x * 13 + 7) & 0xFF);
    }
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    for (0..7) |p| {
        const pw = adam7PassDim(8, adam7_x0[p], adam7_xs[p]);
        const ph = adam7PassDim(8, adam7_y0[p], adam7_ys[p]);
        if (pw == 0 or ph == 0) continue;
        for (0..ph) |py| {
            try raw.append(alloc, 0);
            const sy = adam7_y0[p] + py * adam7_ys[p];
            for (0..pw) |px| {
                const sx = adam7_x0[p] + px * adam7_xs[p];
                try raw.append(alloc, expected[sy * 8 + sx]);
            }
        }
    }
    const png_i = try testBuildPng(alloc, 8, 8, 8, 0, 1, null, null, raw.items);
    defer alloc.free(png_i);
    var dst: [64]u8 = undefined;
    var scratch: [256]u8 = undefined;
    const img = try decodePngToGray8(png_i, &dst, &scratch);
    try std.testing.expectEqualSlices(u8, &expected, img.pixels);
}

test "RA8FW-2423: streaming PNG decodes tall 800x600 RGB PNG (1.44 MiB raw) inside 48 KiB scratch with zero OOM" {
    const alloc = std.testing.allocator;
    const w: u32 = 800;
    const h: u32 = 600;
    const stride: usize = 1 + w * 3;
    const raw = try alloc.alloc(u8, h * stride);
    defer alloc.free(raw);
    for (0..h) |y| {
        const rs = y * stride;
        raw[rs] = 0;
        const v: u8 = if (y < 300) 30 else 220;
        @memset(raw[rs + 1 .. rs + stride], v);
    }
    const png_bytes = try testBuildPng(alloc, w, h, 8, 2, 0, null, null, raw);
    defer alloc.free(png_bytes);

    // Only 48 KiB scratch total (30x smaller than 1.44 MiB raw inflated stream!).
    const tiny_g8 = try alloc.alloc(u8, 4096);
    defer alloc.free(tiny_g8);
    const tiny_dec = try alloc.alloc(u8, 48 * 1024);
    defer alloc.free(tiny_dec);

    var fb: [80 * 60]u8 = @splat(0);
    var surf = ui_gfx.Surface.init(80, 60, &fb, .gray8);
    const info = try decodePngToSurface(png_bytes, &surf, surf.bounds(), tiny_g8, tiny_dec, .{
        .scale_mode = .stretch,
        .dither = .nearest,
    });
    try std.testing.expectEqual(@as(u32, 800), info.widthPx());
    try std.testing.expectEqual(@as(u32, 600), info.heightPx());
    try std.testing.expectEqual(@as(u8, 30), fb[10 * 80 + 40]);
    try std.testing.expectEqual(@as(u8, 220), fb[45 * 80 + 40]);
}
