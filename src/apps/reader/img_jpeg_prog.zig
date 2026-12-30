//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Progressive JPEG (`SOF2`) and multi-scan sequential JPEG decoder.
//! Implements ITU-T T.81 spectral selection and successive approximation
//! (DC first/refine + AC first/refine with EOBn runs and DRI restarts), plus
//! adaptive coefficient budgeting so very large progressive images never OOM
//! caller SDRAM scratch.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const cbz_decoder = @import("cbz_decoder.zig");
const jpeg = @import("jpeg_gray_decoder.zig");
const scaler = @import("img_stream_scaler.zig");

pub const DecodeError = cbz_decoder.DecodeError;
pub const DecodeOptions = cbz_decoder.DecodeOptions;
pub const Gray8Image = cbz_decoder.Gray8Image;
const unit_qt: [64]u8 = @splat(1);
const ScanNext = struct { next_marker: u8, next_pos: usize };

const ProgGrid = struct {
    kept_comps: u8 = 1,
    coeffs_per_block: usize = 64,
    comp_bx: [4]usize = .{ 0, 0, 0, 0 },
    comp_by: [4]usize = .{ 0, 0, 0, 0 },
    comp_base: [4]usize = .{ 0, 0, 0, 0 },
    mcus_x: usize = 0,
    mcus_y: usize = 0,
    mcu_w: usize = 8,
    mcu_h: usize = 8,
    coeffs: []i16 = &.{},

    fn blockSlice(self: *const ProgGrid, ci: usize, bx: usize, by: usize) []i16 {
        const off = self.comp_base[ci] + (by * self.comp_bx[ci] + bx) * self.coeffs_per_block;
        return self.coeffs[off .. off + self.coeffs_per_block];
    }
};

fn initProgGrid(st: *const jpeg.JpegState, scratch: []u8) DecodeError!ProgGrid {
    const mcu_w: usize = if (st.num_comps == 1) 8 else @as(usize, st.max_h) * 8;
    const mcu_h: usize = if (st.num_comps == 1) 8 else @as(usize, st.max_v) * 8;
    const mcus_x = (@as(usize, st.width) + mcu_w - 1) / mcu_w;
    const mcus_y = (@as(usize, st.height) + mcu_h - 1) / mcu_h;
    const kept: u8 = if (st.needsAllComps()) st.num_comps else 1;

    var grid = ProgGrid{ .kept_comps = kept, .mcus_x = mcus_x, .mcus_y = mcus_y, .mcu_w = mcu_w, .mcu_h = mcu_h };
    var total_blocks: u32 = 0;
    for (0..kept) |ci| {
        const c = st.comps[ci];
        const bx = if (st.num_comps == 1) mcus_x else mcus_x * c.h_samp;
        const by = if (st.num_comps == 1) mcus_y else mcus_y * c.v_samp;
        grid.comp_bx[ci] = bx;
        grid.comp_by[ci] = by;
        total_blocks +|= @as(u32, @intCast(bx)) *| @as(u32, @intCast(by));
    }
    if (total_blocks == 0) return error.InvalidJpeg;

    const pad = @intFromPtr(scratch.ptr) & 1;
    if (pad >= scratch.len) return error.BufferTooSmall;
    const avail_i16: u32 = @intCast((scratch.len - pad) / 2);

    var chosen: usize = 64;
    while (chosen > 0 and total_blocks *| chosen > avail_i16) : (chosen >>= 2) {}
    if (chosen == 0) return error.BufferTooSmall;
    grid.coeffs_per_block = chosen;

    var cur_off: usize = 0;
    for (0..kept) |ci| {
        grid.comp_base[ci] = cur_off;
        cur_off += grid.comp_bx[ci] * grid.comp_by[ci] * chosen;
    }
    grid.coeffs = std.mem.bytesAsSlice(i16, @as([]align(@alignOf(i16)) u8, @alignCast(scratch[pad .. pad + cur_off * 2])));
    @memset(grid.coeffs, 0);
    return grid;
}

fn nonInterleavedBlocks(dim: u16, samp: u8, max_samp: u8) usize {
    return @max((((@as(usize, dim) * samp + max_samp - 1) / max_samp) + 7) / 8, 1);
}

noinline fn shiftClamp16(v: i32, al: u4) i16 {
    return @intCast(std.math.clamp(std.math.clamp(v, -32768, 32767) << al, -32768, 32767));
}

noinline fn readEobRun(br: *jpeg.JpegBitReader, r: usize) u32 {
    return (@as(u32, 1) << @as(u5, @intCast(r))) + (if (r > 0) br.readBits(@intCast(r)) else 0);
}

noinline fn refineCoeff(br: *jpeg.JpegBitReader, coeff: *i16, p1: i16, m1: i16) void {
    if (br.readBit() == 1) {
        if (coeff.* > 0) {
            if ((coeff.* & p1) == 0) coeff.* +|= p1;
        } else if (((-coeff.*) & p1) == 0) {
            coeff.* +|= m1;
        }
    }
}

noinline fn decodeScanBlock(br: *jpeg.JpegBitReader, st: *const jpeg.JpegState, ci: usize, dc_pred: *i32, eobrun: *u32, al: u4, blk_opt: ?[]i16) DecodeError!void {
    const c = st.comps[ci];
    if (!st.is_progressive) {
        var tmp_c: [64]i32 = undefined;
        _ = try jpeg.decodeJpegBlock(br, &st.dc_huff[c.dc_tbl], &st.ac_huff[c.ac_tbl], &unit_qt, dc_pred, if (blk_opt != null) &tmp_c else null);
        if (blk_opt) |blk| {
            for (0..blk.len) |zk| blk[zk] = @intCast(std.math.clamp(tmp_c[jpeg.ZIGZAG[zk]], -32768, 32767));
        }
        return;
    }
    if (st.scan_ss == 0) {
        if (st.scan_se != 0) return error.InvalidJpeg;
        if (st.scan_ah == 0) {
            const cat = st.dc_huff[c.dc_tbl].decode(br);
            if (cat > 11) return error.InvalidJpeg;
            dc_pred.* = std.math.clamp(dc_pred.* +| br.receiveExtend(@intCast(cat)), -65535, 65535);
            if (blk_opt) |blk| blk[0] = shiftClamp16(dc_pred.*, al);
        } else {
            const bit = br.readBit();
            if (blk_opt) |blk| if (bit == 1) {
                blk[0] |= (@as(i16, 1) << al);
            };
        }
        if (br.err) |e| return e;
        return;
    }
    const ac_h = &st.ac_huff[c.ac_tbl];
    const ss = st.scan_ss;
    const se = st.scan_se;
    if (st.scan_ah == 0) {
        if (eobrun.* > 0) {
            eobrun.* -= 1;
            return;
        }
        var k: usize = ss;
        while (k <= se) {
            const rs = ac_h.decode(br);
            if (br.err) |e| return e;
            const r: usize = rs >> 4;
            const s: u5 = @intCast(rs & 0x0F);
            if (s == 0) {
                if (r == 15) {
                    k += 16;
                    continue;
                }
                eobrun.* = readEobRun(br, r) - 1;
                break;
            }
            if (s > 10 or k + r > se) return error.InvalidJpeg;
            k += r;
            const val = br.receiveExtend(s);
            if (blk_opt) |blk| if (k < blk.len) {
                blk[k] = shiftClamp16(val, al);
            };
            k += 1;
        }
        if (br.err) |e| return e;
        return;
    }
    // AC refinement scan (Ah > 0).
    const p1: i16 = @as(i16, 1) << al;
    const m1: i16 = -p1;
    var k: usize = ss;
    if (eobrun.* == 0) {
        while (k <= se) {
            const rs = ac_h.decode(br);
            if (br.err) |e| return e;
            var r: usize = rs >> 4;
            const s: u8 = rs & 0x0F;
            var new_val: i16 = 0;
            if (s != 0) {
                if (s != 1) return error.InvalidJpeg;
                new_val = if (br.readBit() == 1) p1 else m1;
            } else if (r != 15) {
                eobrun.* = readEobRun(br, r);
                break;
            }
            while (k <= se) : (k += 1) {
                if (blk_opt) |blk| if (k < blk.len and blk[k] != 0) {
                    refineCoeff(br, &blk[k], p1, m1);
                    continue;
                };
                if (r == 0) break;
                r -= 1;
            }
            if (s != 0) {
                if (k > se) return error.InvalidJpeg;
                if (blk_opt) |blk| if (k < blk.len) {
                    blk[k] = new_val;
                };
                k += 1;
            } else if (k <= se) {
                k += 1;
            }
        }
    }
    if (eobrun.* > 0) {
        while (k <= se) : (k += 1) {
            if (blk_opt) |blk| if (k < blk.len and blk[k] != 0) refineCoeff(br, &blk[k], p1, m1);
        }
        eobrun.* -= 1;
    }
    if (br.err) |e| return e;
}

noinline fn skipEntropyUntilMarker(bytes: []const u8, start_pos: usize) DecodeError!ScanNext {
    var pos = start_pos;
    while (pos < bytes.len) {
        if (bytes[pos] != 0xFF) {
            pos += 1;
            continue;
        }
        while (pos < bytes.len and bytes[pos] == 0xFF) : (pos += 1) {}
        if (pos >= bytes.len) break;
        const m = bytes[pos];
        pos += 1;
        if (m == 0x00 or (m >= 0xD0 and m <= 0xD7)) continue;
        return .{ .next_marker = m, .next_pos = pos };
    }
    return .{ .next_marker = 0xD9, .next_pos = pos };
}

fn decodeSingleScan(bytes: []const u8, st: *jpeg.JpegState, grid: *const ProgGrid) DecodeError!ScanNext {
    if (st.scan_comps == 1 and st.scan_order[0] >= grid.kept_comps and st.scan_ss > 0) {
        return skipEntropyUntilMarker(bytes, st.sos_data_pos);
    }
    if (st.scan_comps > 1 and st.is_progressive and (st.scan_ss != 0 or st.scan_se != 0)) return error.InvalidJpeg;
    for (0..st.scan_comps) |si| {
        const c = st.comps[st.scan_order[si]];
        if (st.scan_ss == 0 and st.scan_ah == 0 and !st.dc_huff[c.dc_tbl].defined) return error.InvalidJpeg;
        if (st.scan_se > 0 and !st.ac_huff[c.ac_tbl].defined) return error.InvalidJpeg;
    }

    var br = jpeg.JpegBitReader{ .src = bytes, .pos = st.sos_data_pos };
    var dc_pred = [4]i32{ 0, 0, 0, 0 };
    var eobrun: u32 = 0;
    var rst_idx: u3 = 0;
    const al: u4 = @intCast(@min(st.scan_al, 13));

    const single = (st.scan_comps == 1);
    const nx = if (single and st.num_comps > 1) nonInterleavedBlocks(st.width, st.comps[st.scan_order[0]].h_samp, st.max_h) else grid.mcus_x;
    const ny = if (single and st.num_comps > 1) nonInterleavedBlocks(st.height, st.comps[st.scan_order[0]].v_samp, st.max_v) else grid.mcus_y;
    const total = nx * ny;
    var unit_idx: usize = 0;

    for (0..ny) |my| {
        for (0..nx) |mx| {
            for (0..st.scan_comps) |si| {
                const ci = st.scan_order[si];
                const c = st.comps[ci];
                const keep = (ci < grid.kept_comps);
                const hc: usize = if (single) 1 else c.h_samp;
                const vc: usize = if (single) 1 else c.v_samp;
                for (0..vc) |bv| {
                    for (0..hc) |bh| {
                        const blk_opt: ?[]i16 = if (keep) grid.blockSlice(ci, mx * hc + bh, my * vc + bv) else null;
                        try decodeScanBlock(&br, st, ci, &dc_pred[ci], &eobrun, al, blk_opt);
                    }
                }
            }
            unit_idx += 1;
            if (st.restart_interval > 0 and unit_idx < total and (unit_idx % st.restart_interval) == 0) {
                try br.consumeRestart(rst_idx);
                rst_idx +%= 1;
                dc_pred = .{ 0, 0, 0, 0 };
                eobrun = 0;
            }
        }
    }
    if (br.marker_hit != 0) return .{ .next_marker = br.marker_hit, .next_pos = br.pos };
    return skipEntropyUntilMarker(bytes, br.pos);
}

fn runAllProgressiveScans(bytes: []const u8, st: *jpeg.JpegState, grid: *const ProgGrid) DecodeError!void {
    var scan_res = try decodeSingleScan(bytes, st, grid);
    var marker = scan_res.next_marker;
    var pos = scan_res.next_pos;
    while (marker != 0xD9 and pos <= bytes.len) {
        if (marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) {
            scan_res = try skipEntropyUntilMarker(bytes, pos);
            marker = scan_res.next_marker;
            pos = scan_res.next_pos;
            continue;
        }
        if (pos + 2 > bytes.len) break;
        const seg_len: usize = jpeg.readU16Be(bytes, pos);
        if (seg_len < 2 or pos + seg_len > bytes.len) return error.TruncatedInput;
        const seg = bytes[pos + 2 .. pos + seg_len];
        pos += seg_len;
        switch (marker) {
            0xDB, 0xC4, 0xDD => try jpeg.handleJpegTableMarker(marker, seg, st),
            0xDA => {
                try jpeg.parseSosSegment(seg, st);
                st.sos_data_pos = pos;
                scan_res = try decodeSingleScan(bytes, st, grid);
                marker = scan_res.next_marker;
                pos = scan_res.next_pos;
                continue;
            },
            else => {},
        }
        if (pos >= bytes.len) break;
        if (bytes[pos] != 0xFF) return error.InvalidJpeg;
        while (pos < bytes.len and bytes[pos] == 0xFF) : (pos += 1) {}
        if (pos >= bytes.len) break;
        marker = bytes[pos];
        pos += 1;
    }
}

fn renderProgMcuRow(st: *jpeg.JpegState, grid: *const ProgGrid, my: usize, rows_in_mcu: usize, strip: []u8, strip_stride: usize) DecodeError!void {
    const all_comps = st.needsAllComps();
    for (0..grid.kept_comps) |ci| if (!st.qt_defined[st.comps[ci].qt_id]) return error.InvalidJpeg;
    for (0..grid.mcus_x) |mx| {
        for (0..grid.kept_comps) |ci| {
            const c = st.comps[ci];
            const qt = &st.qts[c.qt_id];
            const v_cnt: usize = if (st.num_comps == 1) 1 else c.v_samp;
            const h_cnt: usize = if (st.num_comps == 1) 1 else c.h_samp;
            const comp_w: usize = h_cnt * 8;
            for (0..v_cnt) |bv| {
                for (0..h_cnt) |bh| {
                    const blk = grid.blockSlice(ci, mx * h_cnt + bh, my * v_cnt + bv);
                    @memset(&st.coeffs, 0);
                    var last_nz: u8 = 0;
                    for (0..blk.len) |zk| {
                        if (blk[zk] != 0) {
                            st.coeffs[jpeg.ZIGZAG[zk]] = std.math.clamp(@as(i32, blk[zk]) * @as(i32, qt[zk]), -32768, 32767);
                            last_nz = @intCast(zk);
                        }
                    }
                    jpeg.idct8x8ToGray8(&st.coeffs, last_nz, &st.idct_tmp, &st.block_px);
                    jpeg.storeDecodedBlock(st, all_comps, ci, mx, grid.mcu_w, bh, bv, comp_w, rows_in_mcu, strip, strip_stride);
                }
            }
        }
        if (all_comps) jpeg.compositeMcuColorToRowStrip(st, mx, grid.mcu_w, rows_in_mcu, strip, strip_stride);
    }
}

pub noinline fn decodeProgressiveCore(
    bytes: []const u8,
    work_buf: []u8,
    sink_opt: ?*scaler.StreamingViewportSink,
    gray8_dst: ?[]u8,
    st: *jpeg.JpegState,
) DecodeError!void {
    const mcu_h: usize = if (st.num_comps == 1) 8 else @as(usize, st.max_v) * 8;
    const strip_need: usize = if (sink_opt != null) @as(usize, st.width) * mcu_h else 0;
    if (work_buf.len <= strip_need) return error.BufferTooSmall;
    const strip_buf = work_buf[0..strip_need];
    const grid = try initProgGrid(st, work_buf[strip_need..]);
    try runAllProgressiveScans(bytes, st, &grid);

    for (0..grid.mcus_y) |my| {
        const y0: u32 = @intCast(my * grid.mcu_h);
        if (sink_opt) |s| if (y0 > s.maxSrcY()) break;
        const rows_in_mcu = @min(grid.mcu_h, @as(usize, st.height) -| (my * grid.mcu_h));
        if (sink_opt) |s| {
            if (y0 + @as(u32, @intCast(rows_in_mcu)) - 1 < s.minSrcY()) continue;
            try renderProgMcuRow(st, &grid, my, rows_in_mcu, strip_buf, st.width);
            for (0..rows_in_mcu) |ry| if (s.pushRow(y0 + @as(u32, @intCast(ry)), strip_buf[ry * st.width .. (ry + 1) * st.width])) return;
        } else if (gray8_dst) |g| {
            try renderProgMcuRow(st, &grid, my, rows_in_mcu, g[y0 * st.width ..], st.width);
        }
    }
}

pub noinline fn decodeProgressiveToGray8(bytes: []const u8, dst_gray8: []u8, decode_scratch: []u8, st: *jpeg.JpegState) DecodeError!Gray8Image {
    const px_count: usize = @as(usize, st.width) * @as(usize, st.height);
    if (dst_gray8.len < px_count) return error.BufferTooSmall;
    var small_stack: [4096]u8 = undefined;
    const safe_dec: []u8 = if (!scaler.slicesOverlap(bytes, decode_scratch)) decode_scratch else &.{};
    const coeff_scratch: []u8 = if (safe_dec.len > 0) safe_dec else &small_stack;
    try decodeProgressiveCore(bytes, coeff_scratch, null, dst_gray8[0..px_count], st);
    return .{ .width = st.width, .height = st.height, .pixels = dst_gray8[0..px_count] };
}

pub noinline fn decodeProgressiveToSink(bytes: []const u8, work_buf: []u8, sink: *scaler.StreamingViewportSink, st: *jpeg.JpegState) DecodeError!void {
    return decodeProgressiveCore(bytes, work_buf, sink, null, st);
}

const ProgBitWriter = struct {
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    buf: u32 = 0,
    cnt: u6 = 0,

    fn putBits(self: *ProgBitWriter, val: u32, n: u5) !void {
        if (n == 0) return;
        self.buf = (self.buf << n) | (val & ((@as(u32, 1) << n) - 1));
        self.cnt += n;
        while (self.cnt >= 8) {
            self.cnt -= 8;
            const b: u8 = @truncate(self.buf >> @as(u5, @intCast(self.cnt)));
            try self.out.append(self.alloc, b);
            if (b == 0xFF) try self.out.append(self.alloc, 0x00);
        }
    }

    fn flush(self: *ProgBitWriter) !void {
        if (self.cnt > 0) {
            const pad: u5 = @intCast(8 - self.cnt);
            try self.putBits((@as(u32, 1) << pad) - 1, pad);
        }
    }
};

fn bitSize(v: i32) u5 {
    var a: u32 = @abs(v);
    var n: u5 = 0;
    while (a > 0) : (a >>= 1) n += 1;
    return n;
}

fn encDiff(bw: *ProgBitWriter, v: i32) !void {
    const cat = bitSize(v);
    try bw.putBits(cat, 4);
    if (cat > 0) {
        const enc: u32 = if (v >= 0) @intCast(v) else @intCast(v + ((@as(i32, 1) << cat) - 1));
        try bw.putBits(enc, cat);
    }
}

test "RA8FW-2424: Progressive JPEG SOF2 decodes multi-scan DC first + DC refine + AC first + AC refine" {
    const alloc = std.testing.allocator;
    var j: std.ArrayList(u8) = .empty;
    defer j.deinit(alloc);

    try j.appendSlice(alloc, &.{ 0xFF, 0xD8, 0xFF, 0xDB, 0x00, 67, 0x00 });
    try j.appendNTimes(alloc, 1, 64);
    try j.appendSlice(alloc, &.{ 0xFF, 0xC2, 0x00, 11, 8, 0, 8, 0, 16, 1, 1, 0x11, 0 });
    try j.appendSlice(alloc, &.{ 0xFF, 0xC4, 0x00, 2 + 29 + 28, 0x00 });
    try j.appendSlice(alloc, &.{ 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    for (0..12) |s| try j.append(alloc, @intCast(s));
    try j.append(alloc, 0x10);
    try j.appendSlice(alloc, &.{ 0, 0, 0, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    for (0..11) |s| try j.append(alloc, @intCast(s));

    try j.appendSlice(alloc, &.{ 0xFF, 0xDA, 0x00, 8, 1, 1, 0x00, 0, 0, 0x01 });
    {
        var bw = ProgBitWriter{ .out = &j, .alloc = alloc };
        try encDiff(&bw, -400);
        try encDiff(&bw, 800);
        try bw.flush();
    }
    try j.appendSlice(alloc, &.{ 0xFF, 0xDA, 0x00, 8, 1, 1, 0x00, 0, 0, 0x10 });
    {
        var bw = ProgBitWriter{ .out = &j, .alloc = alloc };
        try bw.putBits(0, 1);
        try bw.putBits(1, 1);
        try bw.flush();
    }
    try j.appendSlice(alloc, &.{ 0xFF, 0xDA, 0x00, 8, 1, 1, 0x00, 1, 63, 0x01 });
    {
        var bw = ProgBitWriter{ .out = &j, .alloc = alloc };
        try encDiff(&bw, 200);
        try bw.putBits(0, 4);
        try bw.putBits(0, 4);
        try bw.flush();
    }
    try j.appendSlice(alloc, &.{ 0xFF, 0xDA, 0x00, 8, 1, 1, 0x00, 1, 63, 0x10 });
    {
        var bw = ProgBitWriter{ .out = &j, .alloc = alloc };
        try bw.putBits(0, 4);
        try bw.putBits(1, 1);
        try bw.putBits(0, 4);
        try bw.flush();
    }
    try j.appendSlice(alloc, &.{ 0xFF, 0xD9 });

    var dst: [128]u8 = undefined;
    var scratch: [2048]u8 = undefined;
    const img = try jpeg.decodeJpegToGray8Scratch(j.items, &dst, &scratch);
    try std.testing.expectEqual(@as(u16, 16), img.width);
    try std.testing.expectEqual(@as(u16, 8), img.height);
    try std.testing.expect(img.pixels[0] > img.pixels[7]);
    try std.testing.expect(img.pixels[8] >= 226 and img.pixels[8] <= 230);
}

test "RA8FW-2424: Adobe CMYK/YCCK (APP14) and 4:1:1 JPEG decode accurately" {
    const alloc = std.testing.allocator;
    var j: std.ArrayList(u8) = .empty;
    defer j.deinit(alloc);

    try j.appendSlice(alloc, &.{ 0xFF, 0xD8, 0xFF, 0xEE, 0x00, 14, 'A', 'd', 'o', 'b', 'e', 0, 100, 0, 0, 0, 0, 0, 0xFF, 0xDB, 0x00, 67, 0x00 });
    try j.appendNTimes(alloc, 1, 64);
    try j.appendSlice(alloc, &.{ 0xFF, 0xC0, 0x00, 20, 8, 0, 8, 0, 8, 4, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0, 4, 0x11, 0, 0xFF, 0xC4, 0x00, 2 + 29 + 18, 0x00 });
    try j.appendSlice(alloc, &.{ 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    for (0..12) |s| try j.append(alloc, @intCast(s));
    try j.appendSlice(alloc, &.{ 0x10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0xFF, 0xDA, 0x00, 14, 4, 1, 0, 2, 0, 3, 0, 4, 0, 0, 63, 0 });
    {
        var bw = ProgBitWriter{ .out = &j, .alloc = alloc };
        inline for (.{ @as(i32, 1016), @as(i32, -1024), @as(i32, -1024), @as(i32, 1016) }) |dc| {
            try encDiff(&bw, dc);
            try bw.putBits(0, 1);
        }
        try bw.flush();
    }
    try j.appendSlice(alloc, &.{ 0xFF, 0xD9 });

    var dst: [64]u8 = undefined;
    const img_cmyk = try jpeg.decodeJpegToGray8(j.items, &dst);
    try std.testing.expectEqual(jpeg.rgbToLuma(255, 0, 0), img_cmyk.pixels[0]);

    j.clearRetainingCapacity();
    try j.appendSlice(alloc, &.{ 0xFF, 0xD8, 0xFF, 0xEE, 0x00, 14, 'A', 'd', 'o', 'b', 'e', 0, 100, 0, 0, 0, 0, 2, 0xFF, 0xDB, 0x00, 67, 0x00 });
    try j.appendNTimes(alloc, 1, 64);
    try j.appendSlice(alloc, &.{ 0xFF, 0xC0, 0x00, 20, 8, 0, 8, 0, 8, 4, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0, 4, 0x11, 0, 0xFF, 0xC4, 0x00, 2 + 29 + 18, 0x00 });
    try j.appendSlice(alloc, &.{ 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    for (0..12) |s| try j.append(alloc, @intCast(s));
    try j.appendSlice(alloc, &.{ 0x10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0xFF, 0xDA, 0x00, 14, 4, 1, 0, 2, 0, 3, 0, 4, 0, 0, 63, 0 });
    {
        var bw = ProgBitWriter{ .out = &j, .alloc = alloc };
        inline for (.{ @as(i32, 72 * 8), @as(i32, 0), @as(i32, 0), @as(i32, 0) }) |dc| {
            try encDiff(&bw, dc);
            try bw.putBits(0, 1);
        }
        try bw.flush();
    }
    try j.appendSlice(alloc, &.{ 0xFF, 0xD9 });

    const img_ycck = try jpeg.decodeJpegToGray8(j.items, &dst);
    try std.testing.expect(img_ycck.pixels[0] >= 99 and img_ycck.pixels[0] <= 102);

    j.clearRetainingCapacity();
    try j.appendSlice(alloc, &.{ 0xFF, 0xD8, 0xFF, 0xDB, 0x00, 67, 0x00 });
    try j.appendNTimes(alloc, 1, 64);
    try j.appendSlice(alloc, &.{ 0xFF, 0xC0, 0x00, 17, 8, 0, 8, 0, 32, 3, 1, 0x41, 0, 2, 0x11, 0, 3, 0x11, 0, 0xFF, 0xC4, 0x00, 2 + 29 + 18, 0x00 });
    try j.appendSlice(alloc, &.{ 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    for (0..12) |s| try j.append(alloc, @intCast(s));
    try j.appendSlice(alloc, &.{ 0x10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0xFF, 0xDA, 0x00, 12, 3, 1, 0, 2, 0, 3, 0, 0, 63, 0 });
    {
        var bw = ProgBitWriter{ .out = &j, .alloc = alloc };
        var y_pred: i32 = 0;
        inline for (.{ @as(i32, 40), @as(i32, 100), @as(i32, 160), @as(i32, 220) }) |ly| {
            const target = (ly - 128) * 8;
            try encDiff(&bw, target - y_pred);
            y_pred = target;
            try bw.putBits(0, 1);
        }
        try encDiff(&bw, 0);
        try bw.putBits(0, 1);
        try encDiff(&bw, 0);
        try bw.putBits(0, 1);
        try bw.flush();
    }
    try j.appendSlice(alloc, &.{ 0xFF, 0xD9 });

    var dst411: [32 * 8]u8 = undefined;
    const img_411 = try jpeg.decodeJpegToGray8(j.items, &dst411);
    try std.testing.expectEqual(@as(u8, 40), img_411.pixels[0]);
    try std.testing.expectEqual(@as(u8, 100), img_411.pixels[8]);
    try std.testing.expectEqual(@as(u8, 160), img_411.pixels[16]);
    try std.testing.expectEqual(@as(u8, 220), img_411.pixels[24]);
}
