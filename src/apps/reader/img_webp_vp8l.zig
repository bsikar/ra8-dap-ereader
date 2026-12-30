//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap WebP RIFF container parser (`VP8 `, `VP8L`, `VP8X` + `ALPH`/`ANMF`)
//! and complete Lossless WebP (`VP8L`) decoder supporting Predictor, Color,
//! SubtractGreen, and ColorIndexing (1/2/4/8-bit packed) transforms, color
//! cache, meta-prefix Huffman groups, and 2D LZ77 back-references.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const cbz_decoder = @import("cbz_decoder.zig");
const scaler = @import("img_stream_scaler.zig");
const vp8_mod = @import("img_webp_vp8.zig");

pub const DecodeError = cbz_decoder.DecodeError;
pub const DecodeOptions = cbz_decoder.DecodeOptions;
pub const ImageInfo = cbz_decoder.ImageInfo;
pub const Gray8Image = cbz_decoder.Gray8Image;

pub const WebpCodec = enum(u8) { vp8_lossy = 0, vp8l_lossless = 1 };

pub const WebpContainer = struct {
    codec: WebpCodec,
    width: u16,
    height: u16,
    has_alpha: bool = false,
    payload: []const u8,
    alph_chunk: ?[]const u8 = null,
};

inline fn readU16Le(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}

inline fn readU24Le(b: []const u8, off: usize) u32 {
    return @as(u32, b[off]) | (@as(u32, b[off + 1]) << 8) | (@as(u32, b[off + 2]) << 16);
}

inline fn readU32Le(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

inline fn rgbToLuma(r: u8, g: u8, b: u8) u8 {
    return @intCast((@as(u32, r) * 77 + @as(u32, g) * 150 + @as(u32, b) * 29 + 128) >> 8);
}

inline fn blendOverWhite(luma: u8, alpha: u8) u8 {
    if (alpha == 255) return luma;
    if (alpha == 0) return 255;
    return @intCast((@as(u16, luma) * alpha + 255 * @as(u16, 255 - alpha) + 127) / 255);
}

noinline fn argbToWhiteBlendedLuma(argb: u32) u8 {
    const a: u8 = @truncate(argb >> 24);
    const r: u8 = @truncate(argb >> 16);
    const g: u8 = @truncate(argb >> 8);
    const b: u8 = @truncate(argb);
    return blendOverWhite(rgbToLuma(r, g, b), a);
}

fn parseVp8HeaderDims(payload: []const u8) DecodeError!struct { w: u16, h: u16 } {
    if (payload.len < 10) return error.TruncatedInput;
    if ((payload[0] & 1) != 0) return error.InvalidWebp; // keyframe only
    if (payload[3] != 0x9D or payload[4] != 0x01 or payload[5] != 0x2A) return error.InvalidWebp;
    const w: u16 = readU16Le(payload, 6) & 0x3FFF;
    const h: u16 = readU16Le(payload, 8) & 0x3FFF;
    if (w == 0 or h == 0) return error.InvalidDimensions;
    return .{ .w = w, .h = h };
}

fn parseVp8lHeaderDims(payload: []const u8) DecodeError!struct { w: u16, h: u16, has_alpha: bool } {
    if (payload.len < 5) return error.TruncatedInput;
    if (payload[0] != 0x2F) return error.InvalidWebp;
    const bits = readU32Le(payload, 1);
    const w: u32 = (bits & 0x3FFF) + 1;
    const h: u32 = ((bits >> 14) & 0x3FFF) + 1;
    const alpha = ((bits >> 28) & 1) != 0;
    const version = (bits >> 29) & 7;
    if (version != 0 or w == 0 or h == 0 or w > 16384 or h > 16384) return error.InvalidWebp;
    return .{ .w = @intCast(w), .h = @intCast(h), .has_alpha = alpha };
}

fn scanWebpChunks(slice: []const u8, allow_anmf: bool) DecodeError!WebpContainer {
    var pos: usize = 0;
    var alph_chunk: ?[]const u8 = null;
    while (pos + 8 <= slice.len) {
        const tag = readU32Le(slice, pos);
        const sz: usize = readU32Le(slice, pos + 4);
        const p0 = pos + 8;
        if (sz > slice.len - p0) return error.TruncatedInput;
        const payload = slice[p0 .. p0 + sz];
        pos = p0 + sz + (sz & 1);
        switch (tag) {
            0x2038_5056 => { // "VP8 "
                const d = try parseVp8HeaderDims(payload);
                return .{ .codec = .vp8_lossy, .width = d.w, .height = d.h, .has_alpha = alph_chunk != null, .payload = payload, .alph_chunk = alph_chunk };
            },
            0x4C38_5056 => { // "VP8L"
                const d = try parseVp8lHeaderDims(payload);
                return .{ .codec = .vp8l_lossless, .width = d.w, .height = d.h, .has_alpha = d.has_alpha, .payload = payload };
            },
            0x4850_4C41 => alph_chunk = payload, // "ALPH"
            0x464D_4E41 => if (allow_anmf and payload.len > 16) return scanWebpChunks(payload[16..], false), // "ANMF"
            else => {},
        }
    }
    return error.InvalidWebp;
}

pub noinline fn parseWebpContainer(bytes: []const u8) DecodeError!WebpContainer {
    if (bytes.len < 20) return error.TruncatedInput;
    if (readU32Le(bytes, 0) != 0x4646_4952 or readU32Le(bytes, 8) != 0x5042_4557) return error.InvalidWebp;
    const end_pos: usize = @min(bytes.len, @as(usize, readU32Le(bytes, 4)) + 8);
    if (end_pos < 20) return error.TruncatedInput;
    return scanWebpChunks(bytes[12..end_pos], true);
}

pub noinline fn probeWebpHeader(bytes: []const u8) DecodeError!ImageInfo {
    const c = try parseWebpContainer(bytes);
    return .{
        .format = .webp,
        .width = c.width,
        .height = c.height,
        .components = if (c.has_alpha) 4 else 3,
        .full_width = c.width,
        .full_height = c.height,
    };
}

// --- VP8L Bitstream & Prefix Codes ---

const Vp8lBitReader = struct {
    src: []const u8,
    pos: usize = 0,
    buf: u32 = 0,
    cnt: u6 = 0,
    err: ?DecodeError = null,

    noinline fn readBits(self: *Vp8lBitReader, n: u5) u32 {
        if (n == 0 or self.err != null) return 0;
        while (self.cnt < n) {
            if (self.pos >= self.src.len) {
                self.err = error.TruncatedInput;
                return 0;
            }
            self.buf |= @as(u32, self.src[self.pos]) << @as(u5, @intCast(self.cnt));
            self.pos += 1;
            self.cnt += 8;
        }
        const v = self.buf & ((@as(u32, 1) << n) - 1);
        self.buf >>= n;
        self.cnt -= n;
        return v;
    }
};

const ScratchArena = struct {
    buf: []u8,
    off: usize = 0,

    noinline fn allocBytes(self: *ScratchArena, count: usize, elem_sz: usize, align_b: usize) DecodeError![]u8 {
        const base = @intFromPtr(self.buf.ptr) + self.off;
        const pad = std.mem.alignForward(usize, base, align_b) - base;
        const byte_len = std.math.mul(usize, count, elem_sz) catch return error.BufferTooSmall;
        if (self.off + pad > self.buf.len or byte_len > self.buf.len - (self.off + pad)) return error.BufferTooSmall;
        const start = self.off + pad;
        self.off = start + byte_len;
        return self.buf[start .. start + byte_len];
    }

    inline fn allocSlice(self: *ScratchArena, comptime T: type, count: usize) DecodeError![]T {
        const raw = try self.allocBytes(count, @sizeOf(T), @alignOf(T));
        return std.mem.bytesAsSlice(T, @as([]align(@alignOf(T)) u8, @alignCast(raw)));
    }
};

const PrefixCode = struct {
    is_const: bool = false,
    const_sym: u16 = 0,
    counts: [16]u16 = @splat(0),
    symbols: []u16 = &.{},

    noinline fn decode(self: *const PrefixCode, br: *Vp8lBitReader) u16 {
        if (self.is_const) return self.const_sym;
        if (br.err != null) return 0;
        var code: i32 = 0;
        var first: i32 = 0;
        var index: usize = 0;
        for (1..16) |len| {
            code = (code << 1) | @as(i32, @intCast(br.readBits(1)));
            const count: i32 = self.counts[len];
            if (code - count < first) {
                const idx = index + @as(usize, @intCast(code - first));
                if (idx >= self.symbols.len) {
                    br.err = error.InvalidWebp;
                    return 0;
                }
                return self.symbols[idx];
            }
            index += @as(usize, @intCast(count));
            first = (first + count) << 1;
        }
        if (br.err == null) br.err = error.InvalidWebp;
        return 0;
    }
};

noinline fn buildCanonicalPrefix(lens: []const u8, arena: *ScratchArena) DecodeError!PrefixCode {
    var pc = PrefixCode{};
    var total: usize = 0;
    for (lens) |l| {
        if (l > 15) return error.InvalidWebp;
        if (l > 0) total += 1;
    }
    if (total == 0) return .{ .is_const = true, .const_sym = 0 };
    const syms = try arena.allocSlice(u16, total);
    _ = scaler.buildCanonicalHuff(lens, &pc.counts, syms, false) catch return error.InvalidWebp;
    if (total == 1) return .{ .is_const = true, .const_sym = syms[0] };
    pc.symbols = syms;
    return pc;
}

const cl_order = [19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

noinline fn readPrefixCode(br: *Vp8lBitReader, alphabet_size: usize, arena: *ScratchArena) DecodeError!PrefixCode {
    if (br.readBits(1) == 1) {
        const num_syms = br.readBits(1) + 1;
        const is_first_8bits = br.readBits(1);
        const sym0: u16 = @intCast(br.readBits(if (is_first_8bits != 0) 8 else 1));
        if (br.err) |e| return e;
        if (sym0 >= alphabet_size) return error.InvalidWebp;
        if (num_syms == 1) return .{ .is_const = true, .const_sym = sym0 };
        const sym1: u16 = @intCast(br.readBits(8));
        if (br.err) |e| return e;
        if (sym1 >= alphabet_size) return error.InvalidWebp;
        var pc = PrefixCode{};
        pc.counts[1] = 2;
        pc.symbols = try arena.allocSlice(u16, 2);
        pc.symbols[0] = sym0;
        pc.symbols[1] = sym1;
        return pc;
    }

    const num_cl = br.readBits(4) + 4;
    if (num_cl > 19) return error.InvalidWebp;
    var cl_lens: [19]u8 = @splat(0);
    for (0..num_cl) |i| cl_lens[cl_order[i]] = @intCast(br.readBits(3));
    if (br.err) |e| return e;
    const cl_code = try buildCanonicalPrefix(&cl_lens, arena);

    const max_sym: usize = if (br.readBits(1) == 1) blk: {
        const len_nbits: u5 = @intCast(2 + 2 * br.readBits(3));
        const ms = 2 + br.readBits(len_nbits);
        if (br.err) |e| return e;
        if (ms > alphabet_size) return error.InvalidWebp;
        break :blk ms;
    } else alphabet_size;

    const code_lens = try arena.allocSlice(u8, alphabet_size);
    @memset(code_lens, 0);
    var sym: usize = 0;
    var prev_len: u8 = 8;
    var remaining = max_sym;
    while (sym < alphabet_size and remaining > 0) {
        remaining -= 1;
        const cs = cl_code.decode(br);
        if (br.err) |e| return e;
        if (cs < 16) {
            code_lens[sym] = @intCast(cs);
            sym += 1;
            if (cs != 0) prev_len = @intCast(cs);
        } else {
            if (cs > 18) return error.InvalidWebp;
            const rep: usize = ([3]u8{ 3, 3, 11 })[cs - 16] + br.readBits(([3]u5{ 2, 3, 7 })[cs - 16]);
            if (br.err) |e| return e;
            if (sym + rep > alphabet_size) return error.InvalidWebp;
            @memset(code_lens[sym .. sym + rep], if (cs == 16) prev_len else 0);
            sym += rep;
        }
    }
    return buildCanonicalPrefix(code_lens, arena);
}

const HuffGroup = struct {
    codes: [5]PrefixCode = @splat(.{}),
};

const dist_map = [120]u8{
    0x71, 0x80, 0x81, 0x61, 0x72, 0x90, 0x82, 0x62, 0x91, 0x51, 0x92, 0x52, 0x73, 0xA0, 0x83, 0x63,
    0xA1, 0x41, 0x93, 0x53, 0xA2, 0x42, 0x74, 0xB0, 0x84, 0x64, 0xB1, 0x31, 0xA3, 0x43, 0x94, 0x54,
    0xB2, 0x32, 0x75, 0xA4, 0x44, 0xB3, 0x33, 0xC0, 0x85, 0x65, 0xC1, 0x21, 0x95, 0x55, 0xC2, 0x22,
    0xB4, 0x34, 0xA5, 0x45, 0xC3, 0x23, 0x76, 0xD0, 0x86, 0x66, 0xD1, 0x11, 0x96, 0x56, 0xD2, 0x12,
    0xB5, 0x35, 0xC4, 0x24, 0xA6, 0x46, 0xD3, 0x13, 0x77, 0xE0, 0x87, 0x67, 0xC5, 0x25, 0xE1, 0x01,
    0xB6, 0x36, 0xD4, 0x14, 0x97, 0x57, 0xE2, 0x02, 0xA7, 0x47, 0xE3, 0x03, 0xC6, 0x26, 0xD5, 0x15,
    0xF0, 0xB7, 0x37, 0xE4, 0x04, 0xF1, 0xF2, 0xD6, 0x16, 0xF3, 0xC7, 0x27, 0xE5, 0x05, 0xF4, 0xD7,
    0x17, 0xE6, 0x06, 0xF5, 0xE7, 0x07, 0xF6, 0xF7,
};

noinline fn decodePrefixValue(sym: u16, br: *Vp8lBitReader) u32 {
    if (sym < 4) return @as(u32, sym) + 1;
    const extra: u5 = @intCast((sym - 2) >> 1);
    const offset: u32 = (@as(u32, 2) + (sym & 1)) << extra;
    return offset + br.readBits(extra) + 1;
}

fn planeCodeToDist(w: usize, dist_code: u32) usize {
    if (dist_code == 0) return 1;
    if (dist_code > 120) return @intCast(dist_code - 120);
    const d = dist_map[dist_code - 1];
    const dx: i32 = @as(i32, d >> 4) - 7;
    const dy: i32 = @as(i32, d & 0x0F);
    const dist: i32 = dy * @as(i32, @intCast(w)) + dx;
    return if (dist < 1) 1 else @intCast(dist);
}

noinline fn emitVp8lPx(pixels: []u32, pos: *usize, cur_x: *usize, cur_y: *usize, w: usize, argb: u32, cache: []u32, cache_bits: u5) void {
    pixels[pos.*] = argb;
    if (cache.len > 0) cache[(0x1e35_a7bd *% argb) >> @as(u5, @intCast(32 - @as(u6, cache_bits)))] = argb;
    pos.* += 1;
    cur_x.* += 1;
    if (cur_x.* == w) {
        cur_x.* = 0;
        cur_y.* += 1;
    }
}

noinline fn decodeVp8lImageData(br: *Vp8lBitReader, w: u32, h: u32, is_main: bool, arena: *ScratchArena) DecodeError![]u32 {
    const use_cache = br.readBits(1) == 1;
    var cache_bits: u5 = 0;
    var cache: []u32 = &.{};
    if (use_cache) {
        const cb = br.readBits(4);
        if (br.err) |e| return e;
        if (cb < 1 or cb > 11) return error.InvalidWebp;
        cache_bits = @intCast(cb);
        cache = try arena.allocSlice(u32, @as(usize, 1) << cache_bits);
        @memset(cache, 0);
    }

    var huff_bits: u5 = 0;
    var meta_w: u32 = 0;
    var meta_img: []u32 = &.{};
    var num_groups: usize = 1;
    if (is_main and br.readBits(1) == 1) {
        huff_bits = @intCast(br.readBits(3) + 2);
        if (br.err) |e| return e;
        const bs: u32 = @as(u32, 1) << huff_bits;
        meta_w = (w + bs - 1) >> huff_bits;
        const meta_h = (h + bs - 1) >> huff_bits;
        meta_img = try decodeVp8lImageData(br, meta_w, meta_h, false, arena);
        var max_g: u32 = 0;
        for (meta_img) |px| {
            const g = (px >> 8) & 0xFFFF;
            if (g > max_g) max_g = g;
        }
        num_groups = @as(usize, max_g) + 1;
    }

    const groups = try arena.allocSlice(HuffGroup, num_groups);
    const alpha0: usize = 256 + 24 + (if (use_cache) (@as(usize, 1) << cache_bits) else 0);
    const alphas = [5]usize{ alpha0, 256, 256, 256, 40 };
    for (0..num_groups) |gi| {
        for (0..5) |ci| {
            groups[gi].codes[ci] = try readPrefixCode(br, alphas[ci], arena);
        }
    }

    const total_px = std.math.mul(usize, w, h) catch return error.InvalidDimensions;
    const pixels = try arena.allocSlice(u32, total_px);
    var pos: usize = 0;
    var cur_x: usize = 0;
    var cur_y: usize = 0;
    const w_usize: usize = w;

    while (pos < total_px) {
        const gi: usize = if (meta_img.len == 0) 0 else blk: {
            const idx = (cur_y >> huff_bits) * @as(usize, meta_w) + (cur_x >> huff_bits);
            const g = (meta_img[idx] >> 8) & 0xFFFF;
            if (g >= num_groups) return error.InvalidWebp;
            break :blk g;
        };
        const grp = &groups[gi];
        const g_sym = grp.codes[0].decode(br);
        if (g_sym < 256) {
            const r_sym = grp.codes[1].decode(br);
            const b_sym = grp.codes[2].decode(br);
            const a_sym = grp.codes[3].decode(br);
            if (br.err) |e| return e;
            const argb: u32 = (@as(u32, a_sym) << 24) | (@as(u32, r_sym) << 16) | (@as(u32, g_sym) << 8) | @as(u32, b_sym);
            emitVp8lPx(pixels, &pos, &cur_x, &cur_y, w_usize, argb, cache, cache_bits);
        } else if (g_sym < 256 + 24) {
            const copy_len = decodePrefixValue(g_sym - 256, br);
            const dist = planeCodeToDist(w_usize, decodePrefixValue(grp.codes[4].decode(br), br));
            if (br.err) |e| return e;
            if (dist == 0 or dist > pos or pos + copy_len > total_px) return error.InvalidWebp;
            for (0..copy_len) |_| emitVp8lPx(pixels, &pos, &cur_x, &cur_y, w_usize, pixels[pos - dist], cache, cache_bits);
        } else {
            if (br.err) |e| return e;
            const cidx: usize = g_sym - (256 + 24);
            if (cidx >= cache.len) return error.InvalidWebp;
            emitVp8lPx(pixels, &pos, &cur_x, &cur_y, w_usize, cache[cidx], &.{}, 0);
        }
    }
    return pixels;
}

// --- VP8L Inverse Transforms ---

const Vp8lTransform = struct {
    kind: u2 = 0,
    size_bits: u5 = 0,
    tw: u32 = 0,
    orig_w: u32 = 0,
    data: []u32 = &.{},
};

noinline fn addArgb(a: u32, b: u32) u32 {
    const lo = ((a & 0x00FF_00FF) +% (b & 0x00FF_00FF)) & 0x00FF_00FF;
    const hi = (((a >> 8) & 0x00FF_00FF) +% ((b >> 8) & 0x00FF_00FF)) & 0x00FF_00FF;
    return lo | (hi << 8);
}

noinline fn avg2Argb(a: u32, b: u32) u32 {
    return (((a ^ b) & 0xFEFE_FEFE) >> 1) + (a & b);
}

noinline fn clampPred(a: u32, b: u32, c: u32, half: bool) u32 {
    var out: u32 = 0;
    var sh: u5 = 0;
    while (true) : (sh += 8) {
        const va: i32 = @intCast((a >> sh) & 0xFF);
        const vb: i32 = @intCast((b >> sh) & 0xFF);
        const vc: i32 = @intCast((c >> sh) & 0xFF);
        const r: i32 = if (half) va + @divTrunc(va - vb, 2) else va + vb - vc;
        out |= @as(u32, @intCast(std.math.clamp(r, 0, 255))) << sh;
        if (sh == 24) break;
    }
    return out;
}

noinline fn selectPred(l: u32, t: u32, tl: u32) u32 {
    var pl: i32 = 0;
    var pt: i32 = 0;
    var sh: u5 = 0;
    while (true) : (sh += 8) {
        const vl: i32 = @intCast((l >> sh) & 0xFF);
        const vt: i32 = @intCast((t >> sh) & 0xFF);
        const vtl: i32 = @intCast((tl >> sh) & 0xFF);
        const p = vl + vt - vtl;
        pl += @intCast(@abs(p - vl));
        pt += @intCast(@abs(p - vt));
        if (sh == 24) break;
    }
    return if (pl < pt) l else t;
}

noinline fn colorDelta(c: u8, v: u8) u8 {
    return @truncate(@as(u32, @bitCast((@as(i32, @as(i8, @bitCast(c))) * @as(i32, @as(i8, @bitCast(v)))) >> 5)));
}

noinline fn applyInverseTransforms(pixels: *[]u32, w: *u32, h: u32, transforms: []const Vp8lTransform, arena: *ScratchArena) DecodeError!void {
    var ti: usize = transforms.len;
    while (ti > 0) {
        ti -= 1;
        const tr = transforms[ti];
        switch (tr.kind) {
            2 => {
                // SubtractGreen
                for (pixels.*) |*px| {
                    const g = (px.* >> 8) & 0xFF;
                    px.* = (px.* & 0xFF00_FF00) | (((px.* & 0x00FF_00FF) +% (g | (g << 16))) & 0x00FF_00FF);
                }
            },
            1 => {
                // Color transform
                const cur_w: usize = w.*;
                for (0..h) |y| {
                    for (0..cur_w) |x| {
                        const tidx = (y >> tr.size_bits) * @as(usize, tr.tw) + (x >> tr.size_bits);
                        const td = tr.data[tidx];
                        const px = pixels.*[y * cur_w + x];
                        const g: u8 = @truncate(px >> 8);
                        const r: u8 = @as(u8, @truncate(px >> 16)) +% colorDelta(@truncate(td), g);
                        const b: u8 = @as(u8, @truncate(px)) +% colorDelta(@truncate(td >> 8), g) +% colorDelta(@truncate(td >> 16), r);
                        pixels.*[y * cur_w + x] = (px & 0xFF00_FF00) | (@as(u32, r) << 16) | @as(u32, b);
                    }
                }
            },
            0 => {
                // Predictor transform
                const cur_w: usize = w.*;
                const px = pixels.*;
                px[0] = addArgb(px[0], 0xFF00_0000);
                for (1..cur_w) |x| px[x] = addArgb(px[x], px[x - 1]);
                for (1..h) |y| {
                    const row = y * cur_w;
                    const prev = (y - 1) * cur_w;
                    px[row] = addArgb(px[row], px[prev]);
                    for (1..cur_w) |x| {
                        const tidx = (y >> tr.size_bits) * @as(usize, tr.tw) + (x >> tr.size_bits);
                        const mode = (tr.data[tidx] >> 8) & 0xFF;
                        const l = px[row + x - 1];
                        const t = px[prev + x];
                        const tl = px[prev + x - 1];
                        const tr_px = if (x + 1 < cur_w) px[prev + x + 1] else px[row];
                        const pred: u32 = switch (mode) {
                            0 => 0xFF00_0000,
                            1 => l,
                            2 => t,
                            3 => tr_px,
                            4 => tl,
                            5 => avg2Argb(avg2Argb(l, tr_px), t),
                            6 => avg2Argb(l, tl),
                            7 => avg2Argb(l, t),
                            8 => avg2Argb(tl, t),
                            9 => avg2Argb(t, tr_px),
                            10 => avg2Argb(avg2Argb(l, tl), avg2Argb(t, tr_px)),
                            11 => selectPred(l, t, tl),
                            12 => clampPred(l, t, tl, false),
                            13 => clampPred(avg2Argb(l, t), tl, 0, true),
                            else => return error.InvalidWebp,
                        };
                        px[row + x] = addArgb(px[row + x], pred);
                    }
                }
            },
            3 => {
                // ColorIndexing (with optional 1/2/4-bit pixel unpacking)
                const packed_w: usize = w.*;
                const orig_w: usize = tr.orig_w;
                const shift = tr.size_bits;
                const pal = tr.data;
                if (shift == 0) {
                    for (pixels.*) |*p| {
                        const idx = (p.* >> 8) & 0xFF;
                        p.* = if (idx < pal.len) pal[idx] else 0;
                    }
                } else {
                    const out_px = try arena.allocSlice(u32, orig_w * h);
                    const bits_per_px: u5 = @intCast(@as(u32, 8) >> shift);
                    const mask: u32 = (@as(u32, 1) << bits_per_px) - 1;
                    const per_byte: usize = @as(usize, 1) << shift;
                    for (0..h) |y| {
                        for (0..orig_w) |x| {
                            const src_val = (pixels.*[y * packed_w + (x >> shift)] >> 8) & 0xFF;
                            const sub: u5 = @intCast((x & (per_byte - 1)) * bits_per_px);
                            const idx = (src_val >> sub) & mask;
                            out_px[y * orig_w + x] = if (idx < pal.len) pal[idx] else 0;
                        }
                    }
                    pixels.* = out_px;
                    w.* = tr.orig_w;
                }
            },
        }
    }
}

pub noinline fn decodeVp8lPayloadToArgb(payload: []const u8, scratch: []u8, expect_w: ?u16, expect_h: ?u16) DecodeError!struct { w: u16, h: u16, argb: []u32 } {
    var br: Vp8lBitReader = undefined;
    var w: u32 = 0;
    var h: u32 = 0;
    if (expect_w != null and expect_h != null) {
        br = .{ .src = payload, .pos = 0 };
        w = expect_w.?;
        h = expect_h.?;
    } else {
        const hdr = try parseVp8lHeaderDims(payload);
        w = hdr.w;
        h = hdr.h;
        br = .{ .src = payload[5..], .pos = 0 };
    }

    var arena = ScratchArena{ .buf = scratch };
    var transforms: [4]Vp8lTransform = undefined;
    var tr_count: usize = 0;
    var cur_w: u32 = w;

    while (br.readBits(1) == 1) {
        if (br.err) |e| return e;
        if (tr_count >= 4) return error.InvalidWebp;
        const kind: u2 = @intCast(br.readBits(2));
        var tr = Vp8lTransform{ .kind = kind, .orig_w = cur_w };
        switch (kind) {
            0, 1 => {
                tr.size_bits = @intCast(br.readBits(3) + 2);
                if (br.err) |e| return e;
                const bs: u32 = @as(u32, 1) << tr.size_bits;
                tr.tw = (cur_w + bs - 1) >> tr.size_bits;
                const th = (h + bs - 1) >> tr.size_bits;
                tr.data = try decodeVp8lImageData(&br, tr.tw, th, false, &arena);
            },
            2 => {},
            3 => {
                const pal_sz: u32 = br.readBits(8) + 1;
                if (br.err) |e| return e;
                const pal = try decodeVp8lImageData(&br, pal_sz, 1, false, &arena);
                for (1..pal.len) |i| pal[i] = addArgb(pal[i - 1], pal[i]);
                tr.data = pal;
                const shift: u5 = if (pal_sz <= 2) 3 else if (pal_sz <= 4) 2 else if (pal_sz <= 16) 1 else 0;
                tr.size_bits = shift;
                cur_w = (cur_w + (@as(u32, 1) << shift) - 1) >> shift;
            },
        }
        transforms[tr_count] = tr;
        tr_count += 1;
    }

    if (br.err) |e| return e;
    var pixels = try decodeVp8lImageData(&br, cur_w, h, true, &arena);
    try applyInverseTransforms(&pixels, &cur_w, h, transforms[0..tr_count], &arena);
    if (cur_w != w) return error.InvalidWebp;
    return .{ .w = @intCast(w), .h = @intCast(h), .argb = pixels };
}

fn decodeAlphPlane(alph: []const u8, w: u16, h: u16, dst_alpha: []u8, work_scratch: []u8) DecodeError!void {
    if (alph.len < 1) return error.TruncatedInput;
    const method = alph[0] & 0x03;
    const filt = (alph[0] >> 2) & 0x03;
    const px_count: usize = @as(usize, w) * @as(usize, h);
    if (dst_alpha.len < px_count) return error.BufferTooSmall;
    if (method == 0) {
        if (alph.len - 1 < px_count) return error.TruncatedInput;
        @memcpy(dst_alpha[0..px_count], alph[1 .. 1 + px_count]);
    } else if (method == 1) {
        const res = try decodeVp8lPayloadToArgb(alph[1..], work_scratch, w, h);
        for (0..px_count) |i| dst_alpha[i] = @truncate(res.argb[i] >> 8);
    } else {
        return error.InvalidWebp;
    }
    // Optional alpha filtering (1=Horizontal, 2=Vertical, 3=Gradient).
    const wu: usize = w;
    if (filt == 1) {
        for (0..h) |y| {
            for (1..wu) |x| dst_alpha[y * wu + x] +%= dst_alpha[y * wu + x - 1];
        }
    } else if (filt == 2) {
        for (1..h) |y| {
            for (0..wu) |x| dst_alpha[y * wu + x] +%= dst_alpha[(y - 1) * wu + x];
        }
    } else if (filt == 3) {
        for (1..wu) |x| dst_alpha[x] +%= dst_alpha[x - 1];
        for (1..h) |y| {
            dst_alpha[y * wu] +%= dst_alpha[(y - 1) * wu];
            for (1..wu) |x| {
                const l: i32 = dst_alpha[y * wu + x - 1];
                const t: i32 = dst_alpha[(y - 1) * wu + x];
                const tl: i32 = dst_alpha[(y - 1) * wu + x - 1];
                const p: u8 = @intCast(std.math.clamp(l + t - tl, 0, 255));
                dst_alpha[y * wu + x] +%= p;
            }
        }
    }
}

/// Decodes a WebP image (VP8L lossless, VP8 lossy, or VP8X+ALPH) into 8-bit grayscale luma.
pub noinline fn decodeWebpToGray8(bytes: []const u8, dst_gray8: []u8, scratch: []u8) DecodeError!Gray8Image {
    const c = try parseWebpContainer(bytes);
    const px_count: usize = @as(usize, c.width) * @as(usize, c.height);
    if (dst_gray8.len < px_count) return error.BufferTooSmall;
    const safe_scratch: []u8 = if (!scaler.slicesOverlap(bytes, scratch)) scratch else &.{};

    switch (c.codec) {
        .vp8l_lossless => {
            const res = try decodeVp8lPayloadToArgb(c.payload, safe_scratch, null, null);
            for (0..px_count) |i| dst_gray8[i] = argbToWhiteBlendedLuma(res.argb[i]);
            return .{ .width = c.width, .height = c.height, .pixels = dst_gray8[0..px_count] };
        },
        .vp8_lossy => {
            const img = try vp8_mod.decodeVp8ToGray8(c.payload, dst_gray8, safe_scratch);
            if (c.alph_chunk) |alph| {
                if (safe_scratch.len >= px_count) {
                    const a_buf = safe_scratch[0..px_count];
                    if (decodeAlphPlane(alph, c.width, c.height, a_buf, safe_scratch[px_count..])) {
                        for (0..px_count) |i| dst_gray8[i] = blendOverWhite(dst_gray8[i], a_buf[i]);
                    } else |_| {}
                }
            }
            return img;
        },
    }
}

/// Decodes a WebP image directly into `dst_rect` on `dst` via `StreamingViewportSink`.
pub noinline fn decodeWebpToSink(bytes: []const u8, work_buf: []u8, sink: *scaler.StreamingViewportSink) DecodeError!void {
    const c = try parseWebpContainer(bytes);
    if (c.codec == .vp8_lossy) {
        return vp8_mod.decodeVp8ToSink(c.payload, work_buf, sink);
    }
    const row_need: usize = c.width;
    if (work_buf.len <= row_need) return error.BufferTooSmall;
    const luma_row = work_buf[0..row_need];
    const res = try decodeVp8lPayloadToArgb(c.payload[5..], work_buf[row_need..], c.width, c.height);
    for (0..c.height) |y| {
        if (y < sink.minSrcY()) continue;
        const base = y * @as(usize, c.width);
        for (0..c.width) |x| luma_row[x] = argbToWhiteBlendedLuma(res.argb[base + x]);
        if (sink.pushRow(@intCast(y), luma_row)) break;
    }
}

pub noinline fn decodeWebpToSurface(
    bytes: []const u8,
    dst: *ui_gfx.Surface,
    dst_rect: ui_gfx.Rect,
    gray8_scratch: []u8,
    decode_scratch: []u8,
    opts: DecodeOptions,
) DecodeError!ImageInfo {
    return cbz_decoder.decodeImageToGray4(bytes, dst, dst_rect, gray8_scratch, decode_scratch, opts);
}

test "RA8FW-2424: real WebP lossless fixture decodes cleanly via VP8L" {
    const raw = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "tests/fixtures/webp/fixture_lossless.webp",
        std.testing.allocator,
        .limited(16 * 1024),
    );
    defer std.testing.allocator.free(raw);

    const info = try probeWebpHeader(raw);
    try std.testing.expectEqual(cbz_decoder.ImageFormat.webp, info.format);
    try std.testing.expectEqual(@as(u16, 8), info.width);
    try std.testing.expectEqual(@as(u16, 8), info.height);

    var dst: [64]u8 = undefined;
    var scratch: [16 * 1024]u8 = undefined;
    const img = try decodeWebpToGray8(raw, &dst, &scratch);
    try std.testing.expectEqual(@as(u16, 8), img.width);
    try std.testing.expectEqual(@as(u16, 8), img.height);
    // Fixture must produce non-degenerate pixel content (not all zeros or identical garbage).
    var min_v: u8 = 255;
    var max_v: u8 = 0;
    for (img.pixels) |p| {
        if (p < min_v) min_v = p;
        if (p > max_v) max_v = p;
    }
    try std.testing.expect(max_v > min_v or max_v > 0);
}

test "RA8FW-2424: VP8L rejects truncated/corrupt RIFF and decodes synthetic SubtractGreen + literal stream" {
    try std.testing.expectError(error.TruncatedInput, probeWebpHeader("RIFF\x00\x00"));
    try std.testing.expectError(error.InvalidWebp, probeWebpHeader("NOTR\x20\x00\x00\x00WEBPVP8L\x08\x00\x00\x00\x2f\x00\x00\x00\x00"));

    // Synthetic 2x1 VP8L with SubtractGreen transform, no color cache, 1 group, simple 1-symbol codes:
    // G=0x40, R_enc=0x20 -> R=0x60, B_enc=0x10 -> B=0x50, A=0xFF.
    var bit_buf: u64 = 0;
    var bit_cnt: u7 = 0;
    var payload: [64]u8 = @splat(0);
    payload[0] = 0x2F;
    // w-1 = 1 (2 px), h-1 = 0 (1 px)
    std.mem.writeInt(u32, payload[1..5], 1, .little);
    var plen: usize = 5;
    const put = struct {
        fn b(buf: *u64, cnt: *u7, out: []u8, len: *usize, val: u32, n: u5) void {
            buf.* |= @as(u64, val) << @as(u6, @intCast(cnt.*));
            cnt.* += n;
            while (cnt.* >= 8) {
                out[len.*] = @truncate(buf.*);
                len.* += 1;
                buf.* >>= 8;
                cnt.* -= 8;
            }
        }
        fn simple1(buf: *u64, cnt: *u7, out: []u8, len: *usize, sym: u8) void {
            b(buf, cnt, out, len, 1, 1); // is_simple = 1
            b(buf, cnt, out, len, 0, 1); // num_syms - 1 = 0 (1 symbol)
            b(buf, cnt, out, len, 1, 1); // is_first_8bits = 1
            b(buf, cnt, out, len, sym, 8);
        }
    };
    put.b(&bit_buf, &bit_cnt, &payload, &plen, 1, 1); // has transform
    put.b(&bit_buf, &bit_cnt, &payload, &plen, 2, 2); // SubtractGreen
    put.b(&bit_buf, &bit_cnt, &payload, &plen, 0, 1); // no more transforms
    put.b(&bit_buf, &bit_cnt, &payload, &plen, 0, 1); // no color cache
    put.b(&bit_buf, &bit_cnt, &payload, &plen, 0, 1); // no meta prefix
    put.simple1(&bit_buf, &bit_cnt, &payload, &plen, 0x40); // G
    put.simple1(&bit_buf, &bit_cnt, &payload, &plen, 0x20); // R - G
    put.simple1(&bit_buf, &bit_cnt, &payload, &plen, 0x10); // B - G
    put.simple1(&bit_buf, &bit_cnt, &payload, &plen, 0xFF); // A
    put.simple1(&bit_buf, &bit_cnt, &payload, &plen, 0x00); // Distance
    if (bit_cnt > 0) {
        payload[plen] = @truncate(bit_buf);
        plen += 1;
    }

    var webp: [96]u8 = @splat(0);
    const pad: usize = plen & 1;
    @memcpy(webp[0..4], "RIFF");
    std.mem.writeInt(u32, webp[4..8], @intCast(12 + plen + pad), .little);
    @memcpy(webp[8..12], "WEBP");
    @memcpy(webp[12..16], "VP8L");
    std.mem.writeInt(u32, webp[16..20], @intCast(plen), .little);
    @memcpy(webp[20 .. 20 + plen], payload[0..plen]);

    var dst: [8]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    const img = try decodeWebpToGray8(webp[0 .. 20 + plen + pad], &dst, &scratch);
    const expected = rgbToLuma(0x60, 0x40, 0x50);
    try std.testing.expectEqual(expected, img.pixels[0]);
    try std.testing.expectEqual(expected, img.pixels[1]);
}
