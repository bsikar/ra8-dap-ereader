//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure freestanding, zero-heap baseline SOF0 JPEG grayscale/YCbCr luma decoder
//! extracted from `cbz_decoder.zig`. Supports caller-owned `*JpegState` via
//! `decodeJpegToGray8WithState` and uses static BSS scratch on `.freestanding`
//! so Cortex-M85 DTCM stack frames stay well below the 32 KiB budget.

const std = @import("std");
const builtin = @import("builtin");
const cbz_decoder = @import("cbz_decoder.zig");

pub const DecodeError = cbz_decoder.DecodeError;
pub const ImageInfo = cbz_decoder.ImageInfo;
pub const Gray8Image = cbz_decoder.Gray8Image;
const max_image_dim = cbz_decoder.max_image_dim;

inline fn readU16Be(bytes: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, bytes[off..][0..2], .big);
}

const ZIGZAG = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const IDCT_COS: [8][8]i32 = blk: {
    @setEvalBranchQuota(10_000);
    var tbl: [8][8]i32 = undefined;
    for (0..8) |u| {
        const alpha: f64 = if (u == 0) 1.0 / @sqrt(8.0) else 0.5;
        for (0..8) |x| {
            const angle = @as(f64, @floatFromInt(2 * x + 1)) * @as(f64, @floatFromInt(u)) * std.math.pi / 16.0;
            tbl[u][x] = @intFromFloat(@round(alpha * @cos(angle) * 2048.0));
        }
    }
    break :blk tbl;
};

pub const JpegHuff = struct {
    defined: bool = false,
    counts: [17]u16 = @splat(0),
    symbols: [256]u8 = @splat(0),

    fn build(self: *JpegHuff, bits: *const [16]u8, syms: []const u8) DecodeError!void {
        self.counts = @splat(0);
        var total: usize = 0;
        var space: i32 = 1;
        for (1..17) |len| {
            const c = bits[len - 1];
            self.counts[len] = c;
            total += c;
            space = (space << 1) - @as(i32, c);
            if (space < 0) return error.InvalidJpeg;
        }
        if (total != syms.len or total > 256) return error.InvalidJpeg;
        @memcpy(self.symbols[0..total], syms);
        self.defined = true;
    }

    fn decode(self: *const JpegHuff, br: *JpegBitReader) DecodeError!u8 {
        var code: i32 = 0;
        var first: i32 = 0;
        var index: usize = 0;
        for (1..17) |len| {
            code = (code << 1) | @as(i32, try br.readBit());
            const count: i32 = self.counts[len];
            if (code - count < first) return self.symbols[index + @as(usize, @intCast(code - first))];
            index += @as(usize, @intCast(count));
            first = (first + count) << 1;
        }
        return error.InvalidJpeg;
    }
};

const JpegBitReader = struct {
    src: []const u8,
    pos: usize,
    bit_buf: u32 = 0,
    bit_cnt: u6 = 0,
    marker_hit: u8 = 0,

    fn fillByte(self: *JpegBitReader) DecodeError!void {
        var b: u8 = 0;
        if (self.marker_hit == 0) {
            if (self.pos >= self.src.len) return error.TruncatedInput;
            b = self.src[self.pos];
            self.pos += 1;
            if (b == 0xFF) {
                while (self.pos < self.src.len and self.src[self.pos] == 0xFF) : (self.pos += 1) {}
                if (self.pos >= self.src.len) return error.TruncatedInput;
                const next = self.src[self.pos];
                self.pos += 1;
                if (next != 0x00) {
                    self.marker_hit = next;
                    b = 0;
                }
            }
        }
        self.bit_buf = (self.bit_buf << 8) | b;
        self.bit_cnt += 8;
    }

    fn readBit(self: *JpegBitReader) DecodeError!u1 {
        if (self.bit_cnt == 0) try self.fillByte();
        self.bit_cnt -= 1;
        return @truncate(self.bit_buf >> @as(u5, @intCast(self.bit_cnt)));
    }

    fn receiveExtend(self: *JpegBitReader, n: u5) DecodeError!i32 {
        if (n == 0) return 0;
        while (self.bit_cnt < n) try self.fillByte();
        self.bit_cnt -= n;
        const v: i32 = @intCast((self.bit_buf >> @as(u5, @intCast(self.bit_cnt))) & ((@as(u32, 1) << n) - 1));
        return if (v < (@as(i32, 1) << (n - 1))) v - ((@as(i32, 1) << n) - 1) else v;
    }

    fn consumeRestart(self: *JpegBitReader, expected_rst: u3) DecodeError!void {
        self.bit_buf = 0;
        self.bit_cnt = 0;
        const expected: u8 = 0xD0 + @as(u8, expected_rst);
        if (self.marker_hit != 0) {
            const m = self.marker_hit;
            self.marker_hit = 0;
            return if (m == expected) {} else error.InvalidJpeg;
        }
        while (self.pos < self.src.len and self.src[self.pos] == 0xFF) : (self.pos += 1) {}
        if (self.pos >= self.src.len) return error.TruncatedInput;
        if (self.src[self.pos] != expected) return error.InvalidJpeg;
        self.pos += 1;
    }
};

pub const JpegComp = struct {
    id: u8 = 0,
    h_samp: u8 = 1,
    v_samp: u8 = 1,
    qt_id: u8 = 0,
    dc_tbl: u8 = 0,
    ac_tbl: u8 = 0,
};

/// Caller-ownable JPEG decoder state (~3.4 KiB), including IDCT block scratch so
/// `decodeJpegToGray8WithState` uses < 256 bytes of DTCM stack.
pub const JpegState = struct {
    width: u16 = 0,
    height: u16 = 0,
    num_comps: u8 = 0,
    has_sof: bool = false,
    comps: [3]JpegComp = @splat(.{}),
    qts: [4][64]u8 = @splat(@splat(0)),
    qt_defined: [4]bool = @splat(false),
    dc_huff: [4]JpegHuff = @splat(.{}),
    ac_huff: [4]JpegHuff = @splat(.{}),
    restart_interval: u16 = 0,
    scan_order: [3]u8 = .{ 0, 1, 2 },
    scan_comps: u8 = 0,
    sos_data_pos: usize = 0,
    coeffs: [64]i32 = @splat(0),
    idct_tmp: [64]i32 = @splat(0),
    block_px: [64]u8 = @splat(0),
};

// Single-threaded CPU0 freestanding BSS state avoids placing ~3.4 KiB on DTCM stack.
var freestanding_jpeg_state: if (builtin.os.tag == .freestanding) JpegState else void = if (builtin.os.tag == .freestanding) .{} else {};

/// Lightweight SOF0 header probe using ~48 bytes of stack (no `JpegState` allocation).
pub noinline fn probeJpegHeader(bytes: []const u8) DecodeError!ImageInfo {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidJpeg;
    var pos: usize = 2;
    while (pos < bytes.len) {
        if (bytes[pos] != 0xFF) return error.InvalidJpeg;
        while (pos < bytes.len and bytes[pos] == 0xFF) : (pos += 1) {}
        if (pos >= bytes.len) return error.TruncatedInput;
        const marker = bytes[pos];
        pos += 1;
        if (marker == 0xD9) return error.TruncatedInput;
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) continue;
        if (pos + 2 > bytes.len) return error.TruncatedInput;
        const seg_len: usize = readU16Be(bytes, pos);
        if (seg_len < 2 or pos + seg_len > bytes.len) return error.TruncatedInput;
        const seg = bytes[pos + 2 .. pos + seg_len];
        pos += seg_len;
        switch (marker) {
            0xC0 => {
                var comps: [3]JpegComp = @splat(.{});
                const hdr = try parseSof0Segment(seg, &comps);
                return .{ .format = .jpeg, .width = hdr.width, .height = hdr.height, .components = hdr.num_comps };
            },
            0xC2, 0xC6, 0xCA, 0xCE => return error.UnsupportedProgressive,
            0xC9, 0xCB, 0xCC, 0xCD, 0xCF => return error.UnsupportedArithmetic,
            0xC1, 0xC3, 0xC5, 0xC7 => return error.UnsupportedFormat,
            0xDA => return error.InvalidJpeg,
            else => {},
        }
    }
    return error.TruncatedInput;
}

const Sof0Info = struct { width: u16, height: u16, num_comps: u8 };

fn parseSof0Segment(seg: []const u8, comps: *[3]JpegComp) DecodeError!Sof0Info {
    if (seg.len < 6) return error.InvalidJpeg;
    if (seg[0] != 8) return error.UnsupportedBitDepth;
    const h = readU16Be(seg, 1);
    const w = readU16Be(seg, 3);
    if (w == 0 or h == 0) return error.InvalidJpeg;
    if (w > max_image_dim or h > max_image_dim) return error.InvalidDimensions;
    const nf = seg[5];
    if (nf != 1 and nf != 3) return error.UnsupportedColorSpace;
    if (seg.len != 6 + @as(usize, nf) * 3) return error.InvalidJpeg;
    for (0..nf) |i| {
        const hs = seg[7 + i * 3] >> 4;
        const vs = seg[7 + i * 3] & 0x0F;
        const qid = seg[8 + i * 3];
        if (hs == 0 or hs > 4 or vs == 0 or vs > 4 or qid >= 4) return error.InvalidJpeg;
        comps[i] = .{ .id = seg[6 + i * 3], .h_samp = hs, .v_samp = vs, .qt_id = qid };
    }
    if (nf == 3 and (comps[0].h_samp > 2 or comps[0].v_samp > 2 or
        comps[1].h_samp != 1 or comps[1].v_samp != 1 or
        comps[2].h_samp != 1 or comps[2].v_samp != 1)) return error.UnsupportedColorSpace;
    return .{ .width = w, .height = h, .num_comps = nf };
}

noinline fn parseJpegMarkers(bytes: []const u8, st: *JpegState) DecodeError!void {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidJpeg;
    @memset(std.mem.asBytes(st), 0);
    st.scan_order = .{ 0, 1, 2 };
    var pos: usize = 2;
    while (pos < bytes.len) {
        if (bytes[pos] != 0xFF) return error.InvalidJpeg;
        while (pos < bytes.len and bytes[pos] == 0xFF) : (pos += 1) {}
        if (pos >= bytes.len) return error.TruncatedInput;
        const marker = bytes[pos];
        pos += 1;
        if (marker == 0xD9) return error.TruncatedInput;
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) continue;
        if (pos + 2 > bytes.len) return error.TruncatedInput;
        const seg_len: usize = readU16Be(bytes, pos);
        if (seg_len < 2 or pos + seg_len > bytes.len) return error.TruncatedInput;
        const seg = bytes[pos + 2 .. pos + seg_len];
        pos += seg_len;
        switch (marker) {
            0xC0 => {
                const hdr = try parseSof0Segment(seg, &st.comps);
                st.width = hdr.width;
                st.height = hdr.height;
                st.num_comps = hdr.num_comps;
                st.has_sof = true;
            },
            0xC2, 0xC6, 0xCA, 0xCE => return error.UnsupportedProgressive,
            0xC9, 0xCB, 0xCC, 0xCD, 0xCF => return error.UnsupportedArithmetic,
            0xC1, 0xC3, 0xC5, 0xC7 => return error.UnsupportedFormat,
            0xDB => {
                var off: usize = 0;
                while (off < seg.len) {
                    if ((seg[off] >> 4) != 0) return error.UnsupportedBitDepth;
                    const tq = seg[off] & 0x0F;
                    off += 1;
                    if (tq >= 4 or off + 64 > seg.len) return error.InvalidJpeg;
                    @memcpy(&st.qts[tq], seg[off .. off + 64]);
                    st.qt_defined[tq] = true;
                    off += 64;
                }
            },
            0xC4 => {
                var off: usize = 0;
                while (off < seg.len) {
                    if (off + 17 > seg.len) return error.InvalidJpeg;
                    const tc = seg[off] >> 4;
                    const th = seg[off] & 0x0F;
                    if (tc > 1 or th >= 4) return error.InvalidJpeg;
                    const bits_ptr: *const [16]u8 = @ptrCast(seg[off + 1 .. off + 17].ptr);
                    var sum: usize = 0;
                    for (bits_ptr) |b| sum += b;
                    off += 17;
                    if (off + sum > seg.len) return error.InvalidJpeg;
                    if (tc == 0) try st.dc_huff[th].build(bits_ptr, seg[off .. off + sum]) else try st.ac_huff[th].build(bits_ptr, seg[off .. off + sum]);
                    off += sum;
                }
            },
            0xDD => {
                if (seg.len != 2) return error.InvalidJpeg;
                st.restart_interval = readU16Be(seg, 0);
            },
            0xDA => {
                if (!st.has_sof or seg.len < 4) return error.InvalidJpeg;
                const ns = seg[0];
                if (ns != st.num_comps or seg.len != 4 + @as(usize, ns) * 2) return error.InvalidJpeg;
                st.scan_comps = ns;
                for (0..ns) |i| {
                    const cs = seg[1 + i * 2];
                    const dc_id = seg[2 + i * 2] >> 4;
                    const ac_id = seg[2 + i * 2] & 0x0F;
                    if (dc_id >= 4 or ac_id >= 4 or !st.dc_huff[dc_id].defined or !st.ac_huff[ac_id].defined) return error.InvalidJpeg;
                    var matched: ?u8 = null;
                    for (0..st.num_comps) |ci| {
                        if (st.comps[ci].id == cs) {
                            matched = @intCast(ci);
                            st.comps[ci].dc_tbl = dc_id;
                            st.comps[ci].ac_tbl = ac_id;
                            break;
                        }
                    }
                    st.scan_order[i] = matched orelse return error.InvalidJpeg;
                }
                const tail = 1 + @as(usize, ns) * 2;
                if (seg[tail] != 0 or seg[tail + 1] != 63 or seg[tail + 2] != 0) return error.UnsupportedProgressive;
                st.sos_data_pos = pos;
                return;
            },
            else => {},
        }
    }
    return error.TruncatedInput;
}

fn decodeJpegBlock(br: *JpegBitReader, dc_h: *const JpegHuff, ac_h: *const JpegHuff, qt: *const [64]u8, dc_pred: *i32, out_coeffs: ?*[64]i32) DecodeError!u8 {
    const dc_cat = try dc_h.decode(br);
    if (dc_cat > 11) return error.InvalidJpeg;
    const next_dc: i64 = @as(i64, dc_pred.*) + @as(i64, try br.receiveExtend(@intCast(dc_cat)));
    dc_pred.* = @intCast(std.math.clamp(next_dc, -65536, 65535));
    if (out_coeffs) |blk| {
        blk.* = @splat(0);
        blk[0] = @intCast(std.math.clamp(@as(i64, dc_pred.*) * @as(i64, qt[0]), -32768, 32767));
    }
    var last_nz: u8 = 0;
    var k: usize = 1;
    while (k < 64) {
        const rs = try ac_h.decode(br);
        if (rs == 0x00) break;
        const size: u8 = rs & 0x0F;
        if (size == 0) {
            if (rs != 0xF0) return error.InvalidJpeg;
            k += 16;
            if (k > 64) return error.InvalidJpeg;
            continue;
        }
        if (size > 10) return error.InvalidJpeg;
        k += rs >> 4;
        if (k >= 64) return error.InvalidJpeg;
        const val = try br.receiveExtend(@intCast(size));
        if (out_coeffs) |blk| blk[ZIGZAG[k]] = std.math.clamp(val * @as(i32, qt[k]), -32768, 32767);
        last_nz = @intCast(k);
        k += 1;
    }
    return last_nz;
}

fn idct8x8ToGray8(coeffs: *const [64]i32, last_nz: u8, tmp: *[64]i32, out: *[64]u8) void {
    if (last_nz == 0) {
        @memset(out, @intCast(std.math.clamp(((coeffs[0] + 4) >> 3) + 128, 0, 255)));
        return;
    }
    for (0..8) |y| {
        const row = coeffs[y * 8 ..][0..8];
        for (0..8) |x| {
            var sum: i32 = 0;
            for (0..8) |u| {
                if (row[u] != 0) sum += row[u] * IDCT_COS[u][x];
            }
            tmp[y * 8 + x] = std.math.clamp((sum + 128) >> 8, -65536, 65535);
        }
    }
    for (0..8) |x| {
        for (0..8) |y| {
            var sum: i32 = 0;
            for (0..8) |v| {
                if (tmp[v * 8 + x] != 0) sum += tmp[v * 8 + x] * IDCT_COS[v][y];
            }
            out[y * 8 + x] = @intCast(std.math.clamp(((sum + (1 << 13)) >> 14) + 128, 0, 255));
        }
    }
}

/// Decodes a baseline SOF0 JPEG into 8-bit luma using caller-supplied `*JpegState`
/// so no ~3.4 KiB decoder state or IDCT scratch is placed on the call stack.
pub noinline fn decodeJpegToGray8WithState(bytes: []const u8, dst_gray8: []u8, st: *JpegState) DecodeError!Gray8Image {
    try parseJpegMarkers(bytes, st);
    const px_count: usize = @as(usize, st.width) * @as(usize, st.height);
    if (dst_gray8.len < px_count) return error.BufferTooSmall;
    for (0..st.num_comps) |ci| {
        if (!st.qt_defined[st.comps[ci].qt_id]) return error.InvalidJpeg;
    }
    const mcu_w: usize = (if (st.num_comps == 1) @as(usize, 1) else st.comps[0].h_samp) * 8;
    const mcu_h: usize = (if (st.num_comps == 1) @as(usize, 1) else st.comps[0].v_samp) * 8;
    const mcus_x: usize = (@as(usize, st.width) + mcu_w - 1) / mcu_w;
    const mcus_y: usize = (@as(usize, st.height) + mcu_h - 1) / mcu_h;
    const total_mcus = mcus_x * mcus_y;
    var br = JpegBitReader{ .src = bytes, .pos = st.sos_data_pos };
    var dc_pred = [3]i32{ 0, 0, 0 };
    var mcu_idx: usize = 0;
    var rst_idx: u3 = 0;
    for (0..mcus_y) |my| {
        for (0..mcus_x) |mx| {
            for (0..st.scan_comps) |si| {
                const ci = st.scan_order[si];
                const c = st.comps[ci];
                const v_cnt: usize = if (st.num_comps == 1) 1 else c.v_samp;
                const h_cnt: usize = if (st.num_comps == 1) 1 else c.h_samp;
                for (0..v_cnt) |bv| {
                    for (0..h_cnt) |bh| {
                        const out_ptr: ?*[64]i32 = if (ci == 0) &st.coeffs else null;
                        const last_nz = try decodeJpegBlock(&br, &st.dc_huff[c.dc_tbl], &st.ac_huff[c.ac_tbl], &st.qts[c.qt_id], &dc_pred[ci], out_ptr);
                        if (ci == 0) {
                            idct8x8ToGray8(&st.coeffs, last_nz, &st.idct_tmp, &st.block_px);
                            const bx = mx * mcu_w + bh * 8;
                            const by = my * mcu_h + bv * 8;
                            const cw = @min(@as(usize, 8), @as(usize, st.width) -| bx);
                            const ch = @min(@as(usize, 8), @as(usize, st.height) -| by);
                            for (0..ch) |ry| {
                                const dst_off = (by + ry) * @as(usize, st.width) + bx;
                                @memcpy(dst_gray8[dst_off .. dst_off + cw], st.block_px[ry * 8 .. ry * 8 + cw]);
                            }
                        }
                    }
                }
            }
            mcu_idx += 1;
            if (st.restart_interval > 0 and mcu_idx < total_mcus and (mcu_idx % st.restart_interval) == 0) {
                try br.consumeRestart(rst_idx);
                rst_idx +%= 1;
                dc_pred = .{ 0, 0, 0 };
            }
        }
    }
    return .{ .width = st.width, .height = st.height, .pixels = dst_gray8[0..px_count] };
}

/// Decodes a baseline SOF0 JPEG (grayscale or YCbCr 4:4:4/4:2:2/4:2:0) into 8-bit luma.
/// On `.freestanding` CPU0, uses static BSS `JpegState` instead of allocating on DTCM stack.
pub noinline fn decodeJpegToGray8(bytes: []const u8, dst_gray8: []u8) DecodeError!Gray8Image {
    if (builtin.os.tag == .freestanding) {
        return decodeJpegToGray8WithState(bytes, dst_gray8, &freestanding_jpeg_state);
    }
    var st: JpegState = undefined;
    return decodeJpegToGray8WithState(bytes, dst_gray8, &st);
}

test "jpeg_gray_decoder probeJpegHeader and caller-owned JpegState decode match" {
    const sof0_1x1_hdr = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xC0,
        0x00, 0x0B,
        0x08, 0x00,
        0x08, 0x00,
        0x10, 0x01,
        0x01, 0x11,
        0x00,
    };
    const info = try probeJpegHeader(&sof0_1x1_hdr);
    try std.testing.expectEqual(@as(u16, 16), info.width);
    try std.testing.expectEqual(@as(u16, 8), info.height);
    try std.testing.expectEqual(@as(u8, 1), info.components);

    // Reject progressive SOF2 and arithmetic SOF9 without needing JpegState.
    const sof2 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC2, 0x00, 0x04, 0x00, 0x00 };
    try std.testing.expectError(error.UnsupportedProgressive, probeJpegHeader(&sof2));
    const sof9 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC9, 0x00, 0x04, 0x00, 0x00 };
    try std.testing.expectError(error.UnsupportedArithmetic, probeJpegHeader(&sof9));

    // Caller-owned JpegState rejects invalid/truncated inputs cleanly.
    var st: JpegState = .{};
    var dst: [128]u8 = undefined;
    try std.testing.expectError(error.InvalidJpeg, decodeJpegToGray8WithState(&.{ 0x00, 0x00, 0x00, 0x00 }, &dst, &st));
    try std.testing.expectError(error.TruncatedInput, decodeJpegToGray8WithState(&sof0_1x1_hdr, &dst, &st));
}

test "jpeg_gray_decoder saturates untrusted JPEG DC predictor in i64 without overflow" {
    var dc_h = JpegHuff{};
    var ac_h = JpegHuff{};
    const bits_one = [16]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try dc_h.build(&bits_one, &.{11}); // cat=11 (+2047)
    try ac_h.build(&bits_one, &.{0x00}); // EOB
    const qt: [64]u8 = @splat(255);
    var dc_pred: i32 = 65_000;
    var coeffs: [64]i32 = undefined;
    // Bit 0 -> dc_cat=11, next 11 ones -> +2047, then 0 -> AC EOB.
    const stream = [_]u8{ 0x7F, 0xF0, 0x00 };
    var br = JpegBitReader{ .src = &stream, .pos = 0 };
    _ = try decodeJpegBlock(&br, &dc_h, &ac_h, &qt, &dc_pred, &coeffs);
    try std.testing.expectEqual(@as(i32, 65535), dc_pred);
    try std.testing.expectEqual(@as(i32, 32767), coeffs[0]);
}
