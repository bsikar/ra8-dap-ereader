//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure freestanding, zero-heap streaming JPEG decoder supporting Baseline
//! (SOF0), Extended Sequential (SOF1), Progressive (SOF2 via `img_jpeg_prog`),
//! Grayscale, YCbCr (4:4:4/4:2:2/4:2:0/4:1:1 with h/v_samp <= 4), Adobe RGB,
//! and Adobe CMYK/YCCK (`APP14`). Streams MCU-row by MCU-row directly into
//! `StreamingViewportSink` so tall webtoons and high-res manga scans render
//! without whole-image SDRAM buffers.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const cbz_decoder = @import("cbz_decoder.zig");
const scaler = @import("img_stream_scaler.zig");
const prog_mod = @import("img_jpeg_prog.zig");

pub const DecodeError = cbz_decoder.DecodeError;
pub const DecodeOptions = cbz_decoder.DecodeOptions;
pub const ImageInfo = cbz_decoder.ImageInfo;
pub const Gray8Image = cbz_decoder.Gray8Image;

pub const JpegColorSpace = enum(u8) {
    gray = 0,
    ycbcr = 1,
    rgb = 2,
    cmyk = 3,
    ycck = 4,
};

pub inline fn readU16Be(bytes: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, bytes[off..][0..2], .big);
}

pub inline fn rgbToLuma(r: u8, g: u8, b: u8) u8 {
    return @intCast((@as(u32, r) * 77 + @as(u32, g) * 150 + @as(u32, b) * 29 + 128) >> 8);
}

pub const ZIGZAG = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const IDCT_COS: [8][4]i16 = blk: {
    @setEvalBranchQuota(10_000);
    var tbl: [8][4]i16 = undefined;
    for (0..8) |u| {
        const alpha: f64 = if (u == 0) 1.0 / @sqrt(8.0) else 0.5;
        for (0..4) |x| {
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

    pub fn build(self: *JpegHuff, bits: *const [16]u8, syms: []const u8) DecodeError!void {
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

    pub noinline fn decode(self: *const JpegHuff, br: *JpegBitReader) u8 {
        if (br.err != null) return 0;
        var code: i32 = 0;
        var first: i32 = 0;
        var index: usize = 0;
        for (1..17) |len| {
            code = (code << 1) | @as(i32, br.readBit());
            const count: i32 = self.counts[len];
            if (code - count < first) return self.symbols[index + @as(usize, @intCast(code - first))];
            index += @as(usize, @intCast(count));
            first = (first + count) << 1;
        }
        if (br.err == null) br.err = error.InvalidJpeg;
        return 0;
    }
};

pub const JpegBitReader = struct {
    src: []const u8,
    pos: usize,
    bit_buf: u32 = 0,
    bit_cnt: u6 = 0,
    marker_hit: u8 = 0,
    err: ?DecodeError = null,

    pub noinline fn fillByte(self: *JpegBitReader) void {
        if (self.err != null) return;
        var b: u8 = 0;
        if (self.marker_hit == 0) {
            if (self.pos >= self.src.len) {
                self.err = error.TruncatedInput;
                return;
            }
            b = self.src[self.pos];
            self.pos += 1;
            if (b == 0xFF) {
                while (self.pos < self.src.len and self.src[self.pos] == 0xFF) : (self.pos += 1) {}
                if (self.pos >= self.src.len) {
                    self.err = error.TruncatedInput;
                    return;
                }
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

    pub noinline fn readBit(self: *JpegBitReader) u1 {
        if (self.bit_cnt == 0) {
            self.fillByte();
            if (self.err != null) return 0;
        }
        self.bit_cnt -= 1;
        return @truncate(self.bit_buf >> @as(u5, @intCast(self.bit_cnt)));
    }

    pub noinline fn readBits(self: *JpegBitReader, n: u5) u32 {
        if (n == 0 or self.err != null) return 0;
        while (self.bit_cnt < n) {
            self.fillByte();
            if (self.err != null) return 0;
        }
        self.bit_cnt -= n;
        return (self.bit_buf >> @as(u5, @intCast(self.bit_cnt))) & ((@as(u32, 1) << n) - 1);
    }

    pub noinline fn receiveExtend(self: *JpegBitReader, n: u5) i32 {
        if (n == 0) return 0;
        const v: i32 = @intCast(self.readBits(n));
        return if (v < (@as(i32, 1) << (n - 1))) v - ((@as(i32, 1) << n) - 1) else v;
    }

    pub noinline fn consumeRestart(self: *JpegBitReader, expected_rst: u3) DecodeError!void {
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

/// Caller-ownable JPEG decoder state (~7.5 KiB), including IDCT and 4-component
/// MCU color scratch so Cortex-M85 DTCM stack frames stay well below budget.
pub const JpegState = struct {
    width: u16 = 0,
    height: u16 = 0,
    num_comps: u8 = 0,
    max_h: u8 = 1,
    max_v: u8 = 1,
    has_sof: bool = false,
    is_progressive: bool = false,
    has_jfif: bool = false,
    adobe_transform: ?u8 = null,
    comps: [4]JpegComp = @splat(.{}),
    qts: [4][64]u8 = @splat(@splat(0)),
    qt_defined: [4]bool = @splat(false),
    dc_huff: [4]JpegHuff = @splat(.{}),
    ac_huff: [4]JpegHuff = @splat(.{}),
    restart_interval: u16 = 0,
    scan_order: [4]u8 = .{ 0, 1, 2, 3 },
    scan_comps: u8 = 0,
    scan_ss: u8 = 0,
    scan_se: u8 = 63,
    scan_ah: u8 = 0,
    scan_al: u8 = 0,
    sos_data_pos: usize = 0,
    coeffs: [64]i32 = @splat(0),
    idct_tmp: [64]i32 = @splat(0),
    block_px: [64]u8 = @splat(0),
    mcu_comp_px: [4][1024]u8 = @splat(@splat(0)),

    pub fn colorSpace(self: *const JpegState) JpegColorSpace {
        if (self.num_comps == 1) return .gray;
        if (self.num_comps == 4) {
            if (self.adobe_transform) |t| {
                if (t == 2) return .ycck;
            }
            return .cmyk;
        }
        if (self.adobe_transform) |t| {
            if (t == 0) return .rgb;
            if (t == 1) return .ycbcr;
        }
        if (!self.has_jfif and self.comps[0].id == 'R' and self.comps[1].id == 'G' and self.comps[2].id == 'B') {
            return .rgb;
        }
        return .ycbcr;
    }

    pub fn needsAllComps(self: *const JpegState) bool {
        return switch (self.colorSpace()) {
            .gray, .ycbcr => false,
            .rgb, .cmyk, .ycck => true,
        };
    }
};

var freestanding_jpeg_state: if (builtin.os.tag == .freestanding) JpegState else void = undefined;

const SofInfo = struct {
    width: u16,
    height: u16,
    num_comps: u8,
    max_h: u8,
    max_v: u8,
};

pub noinline fn parseSofSegment(seg: []const u8, comps: *[4]JpegComp) DecodeError!SofInfo {
    if (seg.len < 6) return error.InvalidJpeg;
    if (seg[0] != 8) return error.UnsupportedBitDepth;
    const h = readU16Be(seg, 1);
    const w = readU16Be(seg, 3);
    if (w == 0 or h == 0) return error.InvalidJpeg;
    if (w > cbz_decoder.max_image_width or h > cbz_decoder.max_image_height) return error.InvalidDimensions;
    const nf = seg[5];
    if (nf != 1 and nf != 3 and nf != 4) return error.UnsupportedColorSpace;
    if (seg.len != 6 + @as(usize, nf) * 3) return error.InvalidJpeg;
    var max_h: u8 = 1;
    var max_v: u8 = 1;
    for (0..nf) |i| {
        const hs = seg[7 + i * 3] >> 4;
        const vs = seg[7 + i * 3] & 0x0F;
        const qid = seg[8 + i * 3];
        if (hs == 0 or hs > 4 or vs == 0 or vs > 4 or qid >= 4) return error.InvalidJpeg;
        comps[i] = .{ .id = seg[6 + i * 3], .h_samp = hs, .v_samp = vs, .qt_id = qid };
        if (hs > max_h) max_h = hs;
        if (vs > max_v) max_v = vs;
    }
    return .{ .width = w, .height = h, .num_comps = nf, .max_h = max_h, .max_v = max_v };
}

pub const JpegMarkerSeg = struct { marker: u8, seg: []const u8 };

pub noinline fn nextJpegMarkerSeg(bytes: []const u8, pos: *usize) DecodeError!JpegMarkerSeg {
    while (pos.* < bytes.len) {
        if (bytes[pos.*] != 0xFF) return error.InvalidJpeg;
        while (pos.* < bytes.len and bytes[pos.*] == 0xFF) : (pos.* += 1) {}
        if (pos.* >= bytes.len) return error.TruncatedInput;
        const marker = bytes[pos.*];
        pos.* += 1;
        if (marker == 0xD9) return error.TruncatedInput;
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) continue;
        if (pos.* + 2 > bytes.len) return error.TruncatedInput;
        const seg_len: usize = readU16Be(bytes, pos.*);
        if (seg_len < 2 or pos.* + seg_len > bytes.len) return error.TruncatedInput;
        const seg = bytes[pos.* + 2 .. pos.* + seg_len];
        pos.* += seg_len;
        return .{ .marker = marker, .seg = seg };
    }
    return error.TruncatedInput;
}

pub noinline fn checkUnsupportedSof(marker: u8) DecodeError!void {
    switch (marker) {
        0xC6, 0xCA, 0xCE => return error.UnsupportedProgressive,
        0xC9, 0xCB, 0xCC, 0xCD, 0xCF => return error.UnsupportedArithmetic,
        0xC3, 0xC5, 0xC7 => return error.UnsupportedFormat,
        else => {},
    }
}

/// Lightweight SOF0/SOF1/SOF2 header probe using minimal stack (no `JpegState` allocation).
pub noinline fn probeJpegHeader(bytes: []const u8) DecodeError!ImageInfo {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidJpeg;
    var pos: usize = 2;
    while (true) {
        const ms = try nextJpegMarkerSeg(bytes, &pos);
        try checkUnsupportedSof(ms.marker);
        if (ms.marker == 0xC0 or ms.marker == 0xC1 or ms.marker == 0xC2) {
            var comps: [4]JpegComp = @splat(.{});
            const hdr = try parseSofSegment(ms.seg, &comps);
            return .{ .format = .jpeg, .width = hdr.width, .height = hdr.height, .components = hdr.num_comps, .full_width = hdr.width, .full_height = hdr.height };
        }
        if (ms.marker == 0xDA) return error.InvalidJpeg;
    }
}

pub noinline fn parseDqtSegment(seg: []const u8, st: *JpegState) DecodeError!void {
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
}

pub noinline fn parseDhtSegment(seg: []const u8, st: *JpegState) DecodeError!void {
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
        if (tc == 0)
            try st.dc_huff[th].build(bits_ptr, seg[off .. off + sum])
        else
            try st.ac_huff[th].build(bits_ptr, seg[off .. off + sum]);
        off += sum;
    }
}

pub noinline fn parseSosSegment(seg: []const u8, st: *JpegState) DecodeError!void {
    if (!st.has_sof or seg.len < 4) return error.InvalidJpeg;
    const ns = seg[0];
    if (ns == 0 or ns > st.num_comps or seg.len != 4 + @as(usize, ns) * 2) return error.InvalidJpeg;
    st.scan_comps = ns;
    const tail = 1 + @as(usize, ns) * 2;
    const ss = seg[tail];
    const se = seg[tail + 1];
    const ah = seg[tail + 2] >> 4;
    const al = seg[tail + 2] & 0x0F;
    if (ss > se or se > 63) return error.InvalidJpeg;
    st.scan_ss = ss;
    st.scan_se = se;
    st.scan_ah = ah;
    st.scan_al = al;

    var mcu_blocks: usize = 0;
    for (0..ns) |i| {
        const cs = seg[1 + i * 2];
        const dc_id = seg[2 + i * 2] >> 4;
        const ac_id = seg[2 + i * 2] & 0x0F;
        if (dc_id >= 4 or ac_id >= 4) return error.InvalidJpeg;
        var matched: ?u8 = null;
        for (0..st.num_comps) |ci| {
            if (st.comps[ci].id == cs) {
                matched = @intCast(ci);
                st.comps[ci].dc_tbl = dc_id;
                st.comps[ci].ac_tbl = ac_id;
                mcu_blocks += @as(usize, st.comps[ci].h_samp) * @as(usize, st.comps[ci].v_samp);
                break;
            }
        }
        st.scan_order[i] = matched orelse return error.InvalidJpeg;
    }
    if (ns > 1 and mcu_blocks > 10) return error.InvalidJpeg;
}

pub noinline fn handleJpegTableMarker(marker: u8, seg: []const u8, st: *JpegState) DecodeError!void {
    switch (marker) {
        0xDB => try parseDqtSegment(seg, st),
        0xC4 => try parseDhtSegment(seg, st),
        0xDD => {
            if (seg.len != 2) return error.InvalidJpeg;
            st.restart_interval = readU16Be(seg, 0);
        },
        else => {},
    }
}

pub noinline fn parseJpegUntilFirstSos(bytes: []const u8, st: *JpegState) DecodeError!void {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.InvalidJpeg;
    @memset(std.mem.asBytes(st), 0);
    st.max_h = 1;
    st.max_v = 1;
    st.scan_order = .{ 0, 1, 2, 3 };
    st.scan_se = 63;
    var pos: usize = 2;
    while (true) {
        const ms = try nextJpegMarkerSeg(bytes, &pos);
        try checkUnsupportedSof(ms.marker);
        switch (ms.marker) {
            0xC0, 0xC1, 0xC2 => {
                const hdr = try parseSofSegment(ms.seg, &st.comps);
                st.width = hdr.width;
                st.height = hdr.height;
                st.num_comps = hdr.num_comps;
                st.max_h = hdr.max_h;
                st.max_v = hdr.max_v;
                st.has_sof = true;
                st.is_progressive = (ms.marker == 0xC2);
            },
            0xE0 => if (ms.seg.len >= 5 and std.mem.eql(u8, ms.seg[0..5], "JFIF\x00")) {
                st.has_jfif = true;
            },
            0xEE => if (ms.seg.len >= 12 and std.mem.eql(u8, ms.seg[0..5], "Adobe")) {
                st.adobe_transform = ms.seg[11];
            },
            0xDB, 0xC4, 0xDD => try handleJpegTableMarker(ms.marker, ms.seg, st),
            0xDA => {
                try parseSosSegment(ms.seg, st);
                st.sos_data_pos = pos;
                return;
            },
            else => {},
        }
    }
}

pub noinline fn decodeJpegBlock(br: *JpegBitReader, dc_h: *const JpegHuff, ac_h: *const JpegHuff, qt: *const [64]u8, dc_pred: *i32, out_coeffs: ?*[64]i32) DecodeError!u8 {
    const dc_cat = dc_h.decode(br);
    if (dc_cat > 11) return error.InvalidJpeg;
    const next_dc: i32 = dc_pred.* +| br.receiveExtend(@intCast(dc_cat));
    if (br.err) |e| return e;
    dc_pred.* = @intCast(std.math.clamp(next_dc, -65535, 65535));
    var last_nz: u8 = 0;
    if (out_coeffs) |co| {
        @memset(co, 0);
        co[0] = @intCast(std.math.clamp(dc_pred.* *| @as(i32, qt[0]), -32768, 32767));
    }
    var k: usize = 1;
    while (k < 64) {
        const rs = ac_h.decode(br);
        if (br.err) |e| return e;
        if (rs == 0x00) break;
        const run: usize = rs >> 4;
        const cat: u5 = @intCast(rs & 0x0F);
        if (cat == 0) {
            if (run != 15) return error.InvalidJpeg;
            k += 16;
            continue;
        }
        if (cat > 10 or k + run >= 64) return error.InvalidJpeg;
        k += run;
        const val = br.receiveExtend(cat);
        if (br.err) |e| return e;
        if (out_coeffs) |co| {
            co[ZIGZAG[k]] = @intCast(std.math.clamp(val *| @as(i32, qt[k]), -32768, 32767));
            last_nz = @intCast(k);
        }
        k += 1;
    }
    return last_nz;
}

pub noinline fn idct8x8ToGray8(coeffs: *const [64]i32, last_nz: u8, tmp: *[64]i32, out: *[64]u8) void {
    if (last_nz == 0) {
        const dc: u8 = @intCast(std.math.clamp(((coeffs[0] + 4) >> 3) + 128, 0, 255));
        @memset(out, dc);
        return;
    }
    for (0..2) |pass| {
        for (0..8) |a| {
            for (0..8) |b| {
                var s: i32 = 0;
                const bi = if (b < 4) b else 7 - b;
                for (0..8) |k| {
                    const c = IDCT_COS[k][bi];
                    const cw: i32 = if (b >= 4 and (k & 1) != 0) -@as(i32, c) else c;
                    s += (if (pass == 0) coeffs[a * 8 + k] else tmp[k * 8 + a]) * cw;
                }
                const v = (s + 1024) >> 11;
                if (pass == 0) {
                    tmp[a * 8 + b] = v;
                } else {
                    out[b * 8 + a] = @intCast(std.math.clamp(v + 128, 0, 255));
                }
            }
        }
    }
}

pub noinline fn storeDecodedBlock(st: *JpegState, all_comps: bool, ci: usize, mx: usize, mcu_w: usize, bh: usize, bv: usize, comp_w: usize, rows_in_mcu: usize, strip: []u8, strip_stride: usize) void {
    if (!all_comps) {
        const bx = mx * mcu_w + bh * 8;
        const by = bv * 8;
        const cw = @min(@as(usize, 8), @as(usize, st.width) -| bx);
        const ch = @min(@as(usize, 8), rows_in_mcu -| by);
        for (0..ch) |ry| @memcpy(strip[(by + ry) * strip_stride + bx ..][0..cw], st.block_px[ry * 8 ..][0..cw]);
    } else {
        for (0..8) |ry| @memcpy(st.mcu_comp_px[ci][(bv * 8 + ry) * comp_w + bh * 8 ..][0..8], st.block_px[ry * 8 ..][0..8]);
    }
}

pub noinline fn compositeMcuColorToRowStrip(st: *const JpegState, mx: usize, mcu_w: usize, rows_in_mcu: usize, strip: []u8, strip_stride: usize) void {
    const cs = st.colorSpace();
    const bx = mx * mcu_w;
    const cw = @min(mcu_w, @as(usize, st.width) -| bx);
    const max_h: usize = st.max_h;
    const max_v: usize = st.max_v;

    for (0..rows_in_mcu) |ry| {
        const dst_row = strip[ry * strip_stride + bx ..][0..cw];
        for (0..cw) |rx| {
            var vals: [4]u8 = .{ 0, 0, 0, 255 };
            for (0..st.num_comps) |ci| {
                const c = st.comps[ci];
                const comp_w: usize = @as(usize, c.h_samp) * 8;
                const cx = (rx * c.h_samp) / max_h;
                const cy = (ry * c.v_samp) / max_v;
                vals[ci] = st.mcu_comp_px[ci][cy * comp_w + cx];
            }
            dst_row[rx] = switch (cs) {
                .gray, .ycbcr => vals[0],
                .rgb => rgbToLuma(vals[0], vals[1], vals[2]),
                .cmyk, .ycck => blk: {
                    const base: u32 = if (cs == .ycck) vals[0] else rgbToLuma(vals[0], vals[1], vals[2]);
                    break :blk @intCast((base * @as(u32, vals[3]) + 127) / 255);
                },
            };
        }
    }
}

fn decodeBaselineMcuRow(
    st: *JpegState,
    br: *JpegBitReader,
    dc_pred: *[4]i32,
    mcu_idx: *usize,
    rst_idx: *u3,
    total_mcus: usize,
    mcus_x: usize,
    mcu_w: usize,
    _: usize,
    rows_in_mcu: usize,
    need_pixels: bool,
    strip: []u8,
    strip_stride: usize,
) DecodeError!void {
    const all_comps = st.needsAllComps();
    for (0..mcus_x) |mx| {
        for (0..st.scan_comps) |si| {
            const ci = st.scan_order[si];
            const c = st.comps[ci];
            const v_cnt: usize = if (st.scan_comps == 1) 1 else c.v_samp;
            const h_cnt: usize = if (st.scan_comps == 1) 1 else c.h_samp;
            const want_comp = need_pixels and (all_comps or ci == 0);
            const comp_w: usize = h_cnt * 8;
            for (0..v_cnt) |bv| {
                for (0..h_cnt) |bh| {
                    const out_ptr: ?*[64]i32 = if (want_comp) &st.coeffs else null;
                    const last_nz = try decodeJpegBlock(br, &st.dc_huff[c.dc_tbl], &st.ac_huff[c.ac_tbl], &st.qts[c.qt_id], &dc_pred[ci], out_ptr);
                    if (want_comp) {
                        idct8x8ToGray8(&st.coeffs, last_nz, &st.idct_tmp, &st.block_px);
                        storeDecodedBlock(st, all_comps, ci, mx, mcu_w, bh, bv, comp_w, rows_in_mcu, strip, strip_stride);
                    }
                }
            }
        }
        if (need_pixels and all_comps) {
            compositeMcuColorToRowStrip(st, mx, mcu_w, rows_in_mcu, strip, strip_stride);
        }
        mcu_idx.* += 1;
        if (st.restart_interval > 0 and mcu_idx.* < total_mcus and (mcu_idx.* % st.restart_interval) == 0) {
            try br.consumeRestart(rst_idx.*);
            rst_idx.* +%= 1;
            dc_pred.* = .{ 0, 0, 0, 0 };
        }
    }
}

fn validateBaselineScanTables(st: *const JpegState) DecodeError!void {
    if (st.scan_ss != 0 or st.scan_se != 63 or st.scan_ah != 0 or st.scan_al != 0) return error.UnsupportedProgressive;
    for (0..st.scan_comps) |si| {
        const ci = st.scan_order[si];
        const c = st.comps[ci];
        if (!st.qt_defined[c.qt_id] or !st.dc_huff[c.dc_tbl].defined or !st.ac_huff[c.ac_tbl].defined) {
            return error.InvalidJpeg;
        }
    }
}

/// Decodes Baseline/Extended/CMYK/YCCK/Progressive JPEG into 8-bit luma using caller-owned `*JpegState`.
pub fn decodeJpegToGray8WithState(bytes: []const u8, dst_gray8: []u8, st: *JpegState) DecodeError!Gray8Image {
    return decodeJpegToGray8WithScratch(bytes, dst_gray8, &.{}, st);
}

noinline fn decodeJpegCore(bytes: []const u8, work_buf: []u8, sink_opt: ?*scaler.StreamingViewportSink, gray8_dst: ?[]u8, st: *JpegState) DecodeError!void {
    try parseJpegUntilFirstSos(bytes, st);
    if (gray8_dst) |g| if (g.len < @as(usize, st.width) * @as(usize, st.height)) return error.BufferTooSmall;
    if (st.is_progressive or st.scan_comps != st.num_comps) {
        var host_prog: if (builtin.os.tag == .freestanding) [0]u8 else [4096]u8 = undefined;
        const safe_w: []u8 = if (!scaler.slicesOverlap(bytes, work_buf)) work_buf else &.{};
        const prog_work: []u8 = if (safe_w.len > 0) safe_w else if (builtin.os.tag != .freestanding) &host_prog else return error.BufferTooSmall;
        return prog_mod.decodeProgressiveCore(bytes, prog_work, sink_opt, gray8_dst, st);
    }
    try validateBaselineScanTables(st);
    const mcu_w: usize = if (st.num_comps == 1) 8 else @as(usize, st.max_h) * 8;
    const mcu_h: usize = if (st.num_comps == 1) 8 else @as(usize, st.max_v) * 8;
    const mcus_x = (@as(usize, st.width) + mcu_w - 1) / mcu_w;
    const mcus_y = (@as(usize, st.height) + mcu_h - 1) / mcu_h;
    const total_mcus = mcus_x * mcus_y;
    if (sink_opt != null and work_buf.len < @as(usize, st.width) * mcu_h) return error.BufferTooSmall;

    var br = JpegBitReader{ .src = bytes, .pos = st.sos_data_pos };
    var dc_pred = [4]i32{ 0, 0, 0, 0 };
    var mcu_idx: usize = 0;
    var rst_idx: u3 = 0;

    for (0..mcus_y) |my| {
        const y0: u32 = @intCast(my * mcu_h);
        if (sink_opt) |s| if (y0 > s.maxSrcY()) break;
        const rows_in_mcu = @min(mcu_h, @as(usize, st.height) -| (my * mcu_h));
        const need_px = if (sink_opt) |s| (y0 + @as(u32, @intCast(rows_in_mcu)) - 1 >= s.minSrcY()) else true;
        const strip = if (sink_opt != null) work_buf else gray8_dst.?[y0 * st.width ..];
        try decodeBaselineMcuRow(st, &br, &dc_pred, &mcu_idx, &rst_idx, total_mcus, mcus_x, mcu_w, mcu_h, rows_in_mcu, need_px, strip, st.width);
        if (sink_opt) |s| if (need_px) {
            for (0..rows_in_mcu) |ry| {
                if (s.pushRow(y0 + @as(u32, @intCast(ry)), strip[ry * st.width .. (ry + 1) * st.width])) return;
            }
        };
    }
}

pub noinline fn decodeJpegToGray8WithScratch(bytes: []const u8, dst_gray8: []u8, decode_scratch: []u8, st: *JpegState) DecodeError!Gray8Image {
    try decodeJpegCore(bytes, decode_scratch, null, dst_gray8, st);
    return .{ .width = st.width, .height = st.height, .pixels = dst_gray8[0 .. @as(usize, st.width) * @as(usize, st.height)] };
}

pub fn decodeJpegToGray8(bytes: []const u8, dst_gray8: []u8) DecodeError!Gray8Image {
    return decodeJpegToGray8Scratch(bytes, dst_gray8, &.{});
}

pub noinline fn decodeJpegToGray8Scratch(bytes: []const u8, dst_gray8: []u8, decode_scratch: []u8) DecodeError!Gray8Image {
    var host_st: if (builtin.os.tag == .freestanding) void else JpegState = undefined;
    const st: *JpegState = if (builtin.os.tag == .freestanding) &freestanding_jpeg_state else &host_st;
    return decodeJpegToGray8WithScratch(bytes, dst_gray8, decode_scratch, st);
}

pub noinline fn decodeJpegToSink(bytes: []const u8, work_buf: []u8, sink: *scaler.StreamingViewportSink) DecodeError!void {
    var host_st: if (builtin.os.tag == .freestanding) void else JpegState = undefined;
    const st: *JpegState = if (builtin.os.tag == .freestanding) &freestanding_jpeg_state else &host_st;
    return decodeJpegCore(bytes, work_buf, sink, null, st);
}

test "jpeg_gray_decoder probeJpegHeader supports SOF0/SOF2/CMYK and rejects arithmetic/hierarchical" {
    const sof0_1x1_hdr = [_]u8{
        0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x0B, 0x08, 0x00, 0x08, 0x00, 0x10, 0x01, 0x01, 0x11, 0x00,
    };
    const info = try probeJpegHeader(&sof0_1x1_hdr);
    try std.testing.expectEqual(@as(u16, 16), info.width);
    try std.testing.expectEqual(@as(u16, 8), info.height);
    try std.testing.expectEqual(@as(u8, 1), info.components);

    // Progressive SOF2 header probes cleanly now!
    const sof2_ok = [_]u8{
        0xFF, 0xD8, 0xFF, 0xC2, 0x00, 0x0B, 0x08, 0x00, 0x10, 0x00, 0x20, 0x01, 0x01, 0x11, 0x00,
    };
    const info2 = try probeJpegHeader(&sof2_ok);
    try std.testing.expectEqual(@as(u16, 32), info2.width);
    try std.testing.expectEqual(@as(u16, 16), info2.height);

    // Hierarchical progressive SOF6 and arithmetic SOF9 are still rejected cleanly.
    const sof6 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC6, 0x00, 0x04, 0x00, 0x00 };
    try std.testing.expectError(error.UnsupportedProgressive, probeJpegHeader(&sof6));
    const sof9 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC9, 0x00, 0x04, 0x00, 0x00 };
    try std.testing.expectError(error.UnsupportedArithmetic, probeJpegHeader(&sof9));

    var st: JpegState = .{};
    var dst: [128]u8 = undefined;
    try std.testing.expectError(error.InvalidJpeg, decodeJpegToGray8WithState(&.{ 0x00, 0x00, 0x00, 0x00 }, &dst, &st));
    try std.testing.expectError(error.TruncatedInput, decodeJpegToGray8WithState(&sof0_1x1_hdr, &dst, &st));
}

test "jpeg_gray_decoder saturates untrusted JPEG DC predictor in i64 without overflow" {
    var dc_h = JpegHuff{};
    var ac_h = JpegHuff{};
    const bits_one = [16]u8{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try dc_h.build(&bits_one, &.{11});
    try ac_h.build(&bits_one, &.{0x00});
    const qt: [64]u8 = @splat(255);
    var dc_pred: i32 = 65_000;
    var coeffs: [64]i32 = undefined;
    const stream = [_]u8{ 0x7F, 0xF0, 0x00 };
    var br = JpegBitReader{ .src = &stream, .pos = 0 };
    _ = try decodeJpegBlock(&br, &dc_h, &ac_h, &qt, &dc_pred, &coeffs);
    try std.testing.expectEqual(@as(i32, 65535), dc_pred);
    try std.testing.expectEqual(@as(i32, 32767), coeffs[0]);
}
