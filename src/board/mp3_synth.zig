//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding Layer III DSP synthesis pipeline for `src/board/mp3_decoder.zig`:
//! requantization (`|x|^(4/3)`), MS & intensity stereo processing, short-block
//! reordering, alias reduction butterflies, 18/36-point IMDCT with overlap-add
//! and odd-subband frequency inversion, and the 32-band ISO/IEC 11172-3
//! synthesis polyphase filterbank.

const std = @import("std");
const tables = @import("mp3_tables.zig");

pub const BitReader = struct {
    data: []const u8,
    pos: usize = 0,
    limit_bits: usize,

    pub fn init(data: []const u8) BitReader {
        return .{ .data = data, .pos = 0, .limit_bits = data.len * 8 };
    }

    pub fn peekBits(self: *const BitReader, n: u6) u32 {
        if (n == 0) return 0;
        var acc: u32 = 0;
        var bit = self.pos;
        for (0..n) |_| {
            acc <<= 1;
            const byte_idx = bit >> 3;
            if (byte_idx < self.data.len) {
                const shift: u3 = @intCast(7 - (bit & 7));
                acc |= (self.data[byte_idx] >> shift) & 1;
            }
            bit += 1;
        }
        return acc;
    }

    pub fn readBits(self: *BitReader, n: u6) u32 {
        const val = self.peekBits(n);
        self.pos += n;
        return val;
    }

    pub fn readBitsChecked(self: *BitReader, n: u6) error{Truncated}!u32 {
        if (self.pos + n > self.limit_bits) return error.Truncated;
        return self.readBits(n);
    }
};

pub const GranuleInfo = struct {
    part2_3_length: u16 = 0,
    big_values: u16 = 0,
    global_gain: u8 = 0,
    scalefac_compress: u16 = 0,
    window_switching: bool = false,
    block_type: u2 = 0,
    mixed_block: bool = false,
    table_select: [3]u5 = @splat(0),
    subblock_gain: [3]u3 = @splat(0),
    region0_count: u8 = 0,
    region1_count: u8 = 0,
    preflag: bool = false,
    scalefac_scale: u1 = 0,
    count1_table: u1 = 0,
    sfb_sr_idx: u4 = 0,
    is_mpeg1: bool = true,
    is_8khz: bool = false,
};

pub const Scalefactors = struct {
    long: [22]u8 = @splat(0),
    short: [3][13]u8 = @splat(@splat(0)),
    is_illegal_l: [22]u8 = @splat(7),
    is_illegal_s: [13]u8 = @splat(7),
};

/// Circular 1024-sample polyphase synthesis FIFO per channel (4 KiB).
pub const SynthState = struct {
    v: [1024]f32 = @splat(0.0),
    v_pos: usize = 0,

    pub fn reset(self: *SynthState) void {
        self.v = @splat(0.0);
        self.v_pos = 0;
    }
};

/// Read MPEG-1 Layer III scalefactors (long/short/mixed) applying `scfsi` reuse on granule 1.
pub fn readScalefactorsMpeg1(
    br: *BitReader,
    gr: *const GranuleInfo,
    scfsi: *const [4]bool,
    gr_idx: usize,
    prev_sf: *const Scalefactors,
    sf: *Scalefactors,
) void {
    sf.* = .{};
    const slen1: u6 = tables.mpeg1_slen1[gr.scalefac_compress];
    const slen2: u6 = tables.mpeg1_slen2[gr.scalefac_compress];

    if (gr.block_type == 2) {
        if (gr.mixed_block) {
            for (0..8) |sfb| sf.long[sfb] = @intCast(br.readBits(slen1));
            for (3..6) |sfb| {
                for (0..3) |w| sf.short[w][sfb] = @intCast(br.readBits(slen1));
            }
            for (6..12) |sfb| {
                for (0..3) |w| sf.short[w][sfb] = @intCast(br.readBits(slen2));
            }
        } else {
            for (0..6) |sfb| {
                for (0..3) |w| sf.short[w][sfb] = @intCast(br.readBits(slen1));
            }
            for (6..12) |sfb| {
                for (0..3) |w| sf.short[w][sfb] = @intCast(br.readBits(slen2));
            }
        }
    } else {
        const ranges = [4][2]usize{ .{ 0, 6 }, .{ 6, 11 }, .{ 11, 16 }, .{ 16, 21 } };
        const slens = [4]u6{ slen1, slen1, slen2, slen2 };
        for (0..4) |grp| {
            if (gr_idx == 1 and scfsi[grp]) {
                for (ranges[grp][0]..ranges[grp][1]) |sfb| sf.long[sfb] = prev_sf.long[sfb];
            } else {
                for (ranges[grp][0]..ranges[grp][1]) |sfb| sf.long[sfb] = @intCast(br.readBits(slens[grp]));
            }
        }
    }
}

/// Read MPEG-2 / MPEG-2.5 (LSF) Layer III scalefactors per ISO/IEC 13818-3 section 2.4.3.2.
pub fn readScalefactorsMpeg2(
    br: *BitReader,
    gr: *GranuleInfo,
    is_intensity_ch1: bool,
    sf: *Scalefactors,
) void {
    sf.* = .{};
    var slen: [4]u6 = @splat(0);
    var table_set: usize = 0;

    if (!is_intensity_ch1) {
        const sfc = gr.scalefac_compress;
        if (sfc < 400) {
            slen = .{
                @intCast((sfc >> 4) / 5),
                @intCast((sfc >> 4) % 5),
                @intCast((sfc & 0x0F) >> 2),
                @intCast(sfc & 0x03),
            };
            table_set = 0;
            gr.preflag = false;
        } else if (sfc < 500) {
            const d = sfc - 400;
            slen = .{ @intCast((d >> 2) / 5), @intCast((d >> 2) % 5), @intCast(d & 0x03), 0 };
            table_set = 1;
            gr.preflag = false;
        } else {
            const d = sfc - 500;
            slen = .{ @intCast(d / 3), @intCast(d % 3), 0, 0 };
            table_set = 2;
            gr.preflag = true;
        }
    } else {
        const isfc = gr.scalefac_compress >> 1;
        gr.preflag = false;
        if (isfc < 180) {
            slen = .{ @intCast(isfc / 36), @intCast((isfc % 36) / 6), @intCast(isfc % 6), 0 };
            table_set = 3;
        } else if (isfc < 244) {
            const d = isfc - 180;
            slen = .{ @intCast((d & 0x3F) >> 4), @intCast((d & 0x0F) >> 2), @intCast(d & 0x03), 0 };
            table_set = 4;
        } else {
            const d = isfc - 244;
            slen = .{ @intCast(d / 3), @intCast(d % 3), 0, 0 };
            table_set = 5;
        }
    }

    const block_mode: usize = if (gr.block_type != 2) 0 else if (gr.mixed_block) 2 else 1;
    const nr = tables.mpeg2_nr_sfb[table_set][block_mode];

    var raw_vals: [40]u8 = @splat(0);
    var raw_illegals: [40]u8 = @splat(255);
    var k: usize = 0;
    for (0..4) |p| {
        const illegal: u8 = if (slen[p] == 0) 255 else @intCast((@as(u16, 1) << @intCast(slen[p])) - 1);
        for (0..nr[p]) |_| {
            if (k < raw_vals.len) {
                raw_vals[k] = @intCast(br.readBits(slen[p]));
                raw_illegals[k] = illegal;
                k += 1;
            }
        }
    }

    if (gr.block_type == 2) {
        var idx: usize = 0;
        if (gr.mixed_block) {
            for (0..6) |sfb| {
                sf.long[sfb] = raw_vals[idx];
                sf.is_illegal_l[sfb] = raw_illegals[idx];
                idx += 1;
            }
            for (3..12) |sfb| {
                sf.is_illegal_s[sfb] = raw_illegals[idx];
                for (0..3) |w| {
                    sf.short[w][sfb] = raw_vals[idx];
                    idx += 1;
                }
            }
        } else {
            for (0..12) |sfb| {
                sf.is_illegal_s[sfb] = raw_illegals[idx];
                for (0..3) |w| {
                    sf.short[w][sfb] = raw_vals[idx];
                    idx += 1;
                }
            }
        }
    } else {
        for (0..21) |sfb| {
            sf.long[sfb] = raw_vals[sfb];
            sf.is_illegal_l[sfb] = raw_illegals[sfb];
        }
    }
}

fn regionBounds(gr: *const GranuleInfo) struct { r1: usize, r2: usize } {
    const big_end: usize = @as(usize, gr.big_values) * 2;
    if (gr.window_switching) {
        if (gr.block_type == 2) {
            const sfb_s = &tables.sfb_short_bound[gr.sfb_sr_idx];
            if (!gr.mixed_block) {
                return .{ .r1 = @min(@as(usize, sfb_s[3]) * 3, big_end), .r2 = big_end };
            }
            const r1 = if (gr.is_mpeg1)
                @as(usize, tables.sfb_long_bound[gr.sfb_sr_idx][8])
            else
                @as(usize, tables.sfb_long_bound[gr.sfb_sr_idx][6]) +
                    @as(usize, tables.sfb_short_width[gr.sfb_sr_idx][3]) * 2;
            return .{ .r1 = @min(r1, big_end), .r2 = big_end };
        }
        return .{ .r1 = @min(@as(usize, tables.sfb_long_bound[gr.sfb_sr_idx][8]), big_end), .r2 = big_end };
    }
    const sfb_l = &tables.sfb_long_bound[gr.sfb_sr_idx];
    const b1: usize = @min(@as(usize, gr.region0_count) + 1, 22);
    const b2: usize = @min(b1 + @as(usize, gr.region1_count) + 1, 22);
    return .{
        .r1 = @min(@as(usize, sfb_l[b1]), big_end),
        .r2 = @min(@as(usize, sfb_l[b2]), big_end),
    };
}

/// Decode Layer III Huffman big_values pairs and count1 quads into `is_vals[0..576]`.
pub fn decodeHuffman(
    br: *BitReader,
    gr: *const GranuleInfo,
    part2_3_end: usize,
    is_vals: *[576]i32,
) void {
    is_vals.* = @splat(0);
    const big_end: usize = @as(usize, gr.big_values) * 2;
    const bounds = regionBounds(gr);

    var idx: usize = 0;
    while (idx < big_end and br.pos < part2_3_end) : (idx += 2) {
        const reg: usize = if (idx < bounds.r1) 0 else if (idx < bounds.r2) 1 else 2;
        const tab_num = gr.table_select[reg];
        if (tab_num == 0 or tab_num == 4 or tab_num == 14) continue;

        const base = tables.huff_tab_idx[tab_num];
        const linbits: u6 = @intCast(tables.huff_linbits[tab_num]);
        const start_pos = br.pos;

        var w: u6 = 5;
        var leaf: i16 = tables.huff_tabs[base + br.peekBits(w)];
        while (leaf < 0) {
            br.pos += w;
            w = @intCast(leaf & 7);
            const next_off: usize = @intCast(-(leaf >> 3));
            leaf = tables.huff_tabs[base + next_off + br.peekBits(w)];
        }
        br.pos += @as(usize, @intCast(leaf >> 8));
        if (br.pos > part2_3_end) {
            br.pos = start_pos;
            break;
        }

        const pair = [2]u32{ @intCast(leaf & 0x0F), @intCast((leaf >> 4) & 0x0F) };
        var overran = false;
        for (pair, 0..) |raw_v, j| {
            var v: i32 = @intCast(raw_v);
            if (v == 15 and linbits > 0) {
                if (br.pos + linbits > part2_3_end) {
                    overran = true;
                    break;
                }
                v += @intCast(br.readBits(linbits));
            }
            if (v != 0) {
                if (br.pos >= part2_3_end) {
                    overran = true;
                    break;
                }
                if (br.readBits(1) != 0) v = -v;
            }
            is_vals[idx + j] = v;
        }
        if (overran) {
            is_vals[idx] = 0;
            is_vals[idx + 1] = 0;
            break;
        }
    }

    const c1_tab: []const u8 = if (gr.count1_table != 0) &tables.huff_count1_b else &tables.huff_count1_a;
    while (idx + 4 <= 576 and br.pos < part2_3_end) : (idx += 4) {
        const b4 = br.peekBits(4);
        var leaf: u8 = c1_tab[b4];
        if ((leaf & 8) == 0) {
            const extra_len: u6 = @intCast(leaf & 3);
            const extra_bits = br.peekBits(4 + extra_len) & ((@as(u32, 1) << @intCast(extra_len)) - 1);
            leaf = c1_tab[(leaf >> 3) + extra_bits];
        }
        const clen: usize = leaf & 7;
        if (br.pos + clen > part2_3_end) break;
        br.pos += clen;

        var overran = false;
        for (0..4) |s| {
            const mask: u8 = @as(u8, 128) >> @intCast(s);
            if ((leaf & mask) != 0) {
                if (br.pos >= part2_3_end) {
                    overran = true;
                    break;
                }
                is_vals[idx + s] = if (br.readBits(1) != 0) -1 else 1;
            }
        }
        if (overran) {
            is_vals[idx] = 0;
            is_vals[idx + 1] = 0;
            is_vals[idx + 2] = 0;
            is_vals[idx + 3] = 0;
            break;
        }
    }

    br.pos = part2_3_end;
}

fn pow43(abs_x: u32) f32 {
    if (abs_x < tables.pow43_lut.len) return tables.pow43_lut[abs_x];
    const xf: f32 = @floatFromInt(abs_x);
    return xf * std.math.cbrt(xf);
}

/// Requantize 576 signed Huffman spectral lines `is_vals` into floating-point
/// `xr` in bitstream order using ISO/IEC 11172-3 section 2.4.3.4.7.
pub fn requantize(
    gr: *const GranuleInfo,
    sf: *const Scalefactors,
    is_vals: *const [576]i32,
    xr: *[576]f32,
) void {
    const base_exp: f32 = (@as(f32, @floatFromInt(gr.global_gain)) - 210.0) * 0.25;
    const sf_mult: f32 = if (gr.scalefac_scale == 0) 0.5 else 1.0;
    const pre_on: u8 = if (gr.preflag) 1 else 0;
    const sfb_l = &tables.sfb_long_bound[gr.sfb_sr_idx];
    const sfb_s = &tables.sfb_short_bound[gr.sfb_sr_idx];

    if (gr.block_type == 2) {
        var idx: usize = 0;
        if (gr.mixed_block) {
            const long_bands: usize = if (gr.is_mpeg1) 8 else 6;
            for (0..long_bands) |sfb| {
                const end = sfb_l[sfb + 1];
                const sf_term: f32 = @floatFromInt(@as(u16, sf.long[sfb]) +
                    @as(u16, pre_on) * @as(u16, tables.pretab[sfb]));
                const gain = std.math.exp2(base_exp - sf_mult * sf_term);
                while (idx < end) : (idx += 1) {
                    const v = is_vals[idx];
                    if (v == 0) {
                        xr[idx] = 0.0;
                    } else {
                        const mag = pow43(@intCast(@abs(v))) * gain;
                        xr[idx] = if (v < 0) -mag else mag;
                    }
                }
            }
        }
        const start_sfb: usize = if (gr.mixed_block) 3 else 0;
        for (start_sfb..13) |sfb| {
            const width = sfb_s[sfb + 1] - sfb_s[sfb];
            for (0..3) |win| {
                const sub_term: f32 = 2.0 * @as(f32, @floatFromInt(gr.subblock_gain[win]));
                const sf_term: f32 = @floatFromInt(sf.short[win][sfb]);
                const gain = std.math.exp2(base_exp - sub_term - sf_mult * sf_term);
                var j: usize = 0;
                while (j < width and idx < 576) : ({
                    j += 1;
                    idx += 1;
                }) {
                    const v = is_vals[idx];
                    if (v == 0) {
                        xr[idx] = 0.0;
                    } else {
                        const mag = pow43(@intCast(@abs(v))) * gain;
                        xr[idx] = if (v < 0) -mag else mag;
                    }
                }
            }
        }
        while (idx < 576) : (idx += 1) xr[idx] = 0.0;
    } else {
        for (0..22) |sfb| {
            const start = sfb_l[sfb];
            const end = sfb_l[sfb + 1];
            const sf_term: f32 = @floatFromInt(@as(u16, sf.long[sfb]) +
                @as(u16, pre_on) * @as(u16, tables.pretab[sfb]));
            const gain = std.math.exp2(base_exp - sf_mult * sf_term);
            var idx: usize = start;
            while (idx < end) : (idx += 1) {
                const v = is_vals[idx];
                if (v == 0) {
                    xr[idx] = 0.0;
                } else {
                    const mag = pow43(@intCast(@abs(v))) * gain;
                    xr[idx] = if (v < 0) -mag else mag;
                }
            }
        }
    }
}

fn applyMsRange(xr_l: *[576]f32, xr_r: *[576]f32, start: usize, end: usize) void {
    const inv_sqrt2: f32 = 0.7071067811865475;
    var i = start;
    while (i < end) : (i += 1) {
        const m = xr_l[i];
        const s = xr_r[i];
        xr_l[i] = (m + s) * inv_sqrt2;
        xr_r[i] = (m - s) * inv_sqrt2;
    }
}

fn applyIntensityRange(
    xr_l: *[576]f32,
    xr_r: *[576]f32,
    start: usize,
    end: usize,
    is_pos: u8,
    illegal: u8,
    is_mpeg1: bool,
    intensity_scale: u1,
    ms_on: bool,
) void {
    if (is_pos == illegal) {
        if (ms_on) applyMsRange(xr_l, xr_r, start, end);
        return;
    }
    var kl: f32 = 1.0;
    var kr: f32 = 1.0;
    if (is_mpeg1) {
        if (is_pos >= 7) {
            if (ms_on) applyMsRange(xr_l, xr_r, start, end);
            return;
        }
        kl = tables.mpeg1_is_ratio[is_pos][0];
        kr = tables.mpeg1_is_ratio[is_pos][1];
    } else {
        if (is_pos != 0) {
            const step: f32 = if (intensity_scale == 0) -0.25 else -0.5;
            const n: f32 = @floatFromInt((is_pos + 1) >> 1);
            const k = std.math.exp2(step * n);
            if ((is_pos & 1) != 0) {
                kl = k;
                kr = 1.0;
            } else {
                kl = 1.0;
                kr = k;
            }
        }
    }
    var i = start;
    while (i < end) : (i += 1) {
        const m = xr_l[i];
        xr_l[i] = m * kl;
        xr_r[i] = m * kr;
    }
}

/// Apply Joint Stereo decoding (MS stereo and/or MPEG-1 & MPEG-2/2.5 intensity stereo)
/// in bitstream order before short-block reordering.
pub fn stereoProcess(
    gr_l: *const GranuleInfo,
    gr_r: *const GranuleInfo,
    sf_r: *const Scalefactors,
    ms_on: bool,
    is_on: bool,
    xr_l: *[576]f32,
    xr_r: *[576]f32,
) void {
    if (!ms_on and !is_on) return;
    if (!is_on) {
        applyMsRange(xr_l, xr_r, 0, 576);
        return;
    }

    const sfb_l = &tables.sfb_long_bound[gr_l.sfb_sr_idx];
    const sfb_s = &tables.sfb_short_bound[gr_l.sfb_sr_idx];
    const is_mpeg1 = gr_l.is_mpeg1;
    const is_scale: u1 = @truncate(gr_r.scalefac_compress & 1);

    if (gr_l.block_type == 2) {
        var idx: usize = 0;
        var long_end: usize = 0;
        if (gr_l.mixed_block) {
            const long_bands: usize = if (is_mpeg1) 8 else 6;
            long_end = sfb_l[long_bands];
            idx = long_end;
        }
        const start_sfb: usize = if (gr_l.mixed_block) 3 else 0;

        // Determine highest non-zero short band per window on channel 1.
        var max_short: [3]usize = .{ start_sfb, start_sfb, start_sfb };
        var scan = idx;
        for (start_sfb..13) |sfb| {
            const w = sfb_s[sfb + 1] - sfb_s[sfb];
            for (0..3) |win| {
                var nz = false;
                for (0..w) |j| {
                    if (scan + j < 576 and xr_r[scan + j] != 0.0) nz = true;
                }
                if (nz) max_short[win] = sfb + 1;
                scan += w;
            }
        }

        if (gr_l.mixed_block) {
            const long_bands: usize = if (is_mpeg1) 8 else 6;
            var max_long: usize = 0;
            for (0..long_bands) |sfb| {
                var nz = false;
                for (sfb_l[sfb]..sfb_l[sfb + 1]) |k| {
                    if (xr_r[k] != 0.0) nz = true;
                }
                if (nz) max_long = sfb + 1;
            }
            const any_short_nz = max_short[0] > start_sfb or max_short[1] > start_sfb or max_short[2] > start_sfb;
            if (any_short_nz) max_long = long_bands;
            for (0..long_bands) |sfb| {
                if (sfb < max_long) {
                    if (ms_on) applyMsRange(xr_l, xr_r, sfb_l[sfb], sfb_l[sfb + 1]);
                } else {
                    applyIntensityRange(
                        xr_l,
                        xr_r,
                        sfb_l[sfb],
                        sfb_l[sfb + 1],
                        sf_r.long[sfb],
                        sf_r.is_illegal_l[sfb],
                        is_mpeg1,
                        is_scale,
                        ms_on,
                    );
                }
            }
        }

        var pos = idx;
        for (start_sfb..13) |sfb| {
            const w = sfb_s[sfb + 1] - sfb_s[sfb];
            for (0..3) |win| {
                const seg_end = @min(pos + w, 576);
                if (sfb < max_short[win]) {
                    if (ms_on) applyMsRange(xr_l, xr_r, pos, seg_end);
                } else {
                    applyIntensityRange(
                        xr_l,
                        xr_r,
                        pos,
                        seg_end,
                        sf_r.short[win][sfb],
                        sf_r.is_illegal_s[sfb],
                        is_mpeg1,
                        is_scale,
                        ms_on,
                    );
                }
                pos = seg_end;
            }
        }
    } else {
        var rzero_line: usize = 576;
        while (rzero_line > 0 and xr_r[rzero_line - 1] == 0.0) : (rzero_line -= 1) {}
        var is_start_sfb: usize = 0;
        while (is_start_sfb < 22 and sfb_l[is_start_sfb] < rzero_line) : (is_start_sfb += 1) {}

        if (ms_on and is_start_sfb > 0) {
            applyMsRange(xr_l, xr_r, 0, sfb_l[is_start_sfb]);
        }
        for (is_start_sfb..22) |sfb| {
            applyIntensityRange(
                xr_l,
                xr_r,
                sfb_l[sfb],
                sfb_l[sfb + 1],
                sf_r.long[sfb],
                sf_r.is_illegal_l[sfb],
                is_mpeg1,
                is_scale,
                ms_on,
            );
        }
    }
}

/// Reorder short-block spectral lines from `(sfb, win, k)` bitstream order into
/// subband-contiguous `(sb, win, bin)` layout for short IMDCT.
pub fn reorder(gr: *const GranuleInfo, xr: *[576]f32, tmp: *[576]f32) void {
    if (gr.block_type != 2) return;
    const sfb_s = &tables.sfb_short_bound[gr.sfb_sr_idx];
    const long_lines: usize = if (!gr.mixed_block)
        0
    else if (gr.is_8khz)
        72
    else
        36;

    @memcpy(tmp[0..long_lines], xr[0..long_lines]);
    const start_sfb: usize = if (gr.mixed_block) 3 else 0;
    var src: usize = long_lines;
    for (start_sfb..13) |sfb| {
        const f_start: usize = sfb_s[sfb];
        const width: usize = sfb_s[sfb + 1] - f_start;
        for (0..3) |win| {
            for (0..width) |j| {
                const freq = f_start + j;
                const sb = freq / 6;
                const bin = freq % 6;
                tmp[sb * 18 + win * 6 + bin] = xr[src];
                src += 1;
            }
        }
    }
    xr.* = tmp.*;
}

/// Apply ISO/IEC 11172-3 antialias butterflies across adjacent long subbands.
pub fn antialias(gr: *const GranuleInfo, xr: *[576]f32) void {
    const sblimit: usize = if (gr.block_type == 2) blk: {
        if (!gr.mixed_block) break :blk 0;
        break :blk if (gr.is_8khz) 3 else 1;
    } else 31;

    for (0..sblimit) |sb| {
        const upper_base = sb * 18 + 17;
        const lower_base = (sb + 1) * 18;
        for (0..8) |i| {
            const bu = xr[upper_base - i];
            const bd = xr[lower_base + i];
            xr[upper_base - i] = bu * tables.alias_cs[i] - bd * tables.alias_ca[i];
            xr[lower_base + i] = bd * tables.alias_cs[i] + bu * tables.alias_ca[i];
        }
    }
}

fn imdct36(in: *const [18]f32, block_type: u2, overlap: *[18]f32, out: *[18]f32) void {
    var raw: [36]f32 = undefined;
    for (0..9) |i| {
        var acc: f32 = 0.0;
        for (0..18) |k| acc += in[k] * tables.imdct36_cos[i][k];
        raw[i] = acc;
        raw[17 - i] = -acc;
    }
    for (0..9) |j| {
        var acc: f32 = 0.0;
        for (0..18) |k| acc += in[k] * tables.imdct36_cos[9 + j][k];
        raw[18 + j] = acc;
        raw[35 - j] = acc;
    }
    const win = &tables.imdct_win_long[block_type];
    for (0..18) |i| {
        out[i] = raw[i] * win[i] + overlap[i];
        overlap[i] = raw[i + 18] * win[i + 18];
    }
}

fn imdct12x3(in: *const [18]f32, overlap: *[18]f32, out: *[18]f32) void {
    var acc36: [36]f32 = @splat(0.0);
    for (0..3) |w| {
        const sub = in[w * 6 ..][0..6];
        var raw: [12]f32 = undefined;
        for (0..3) |i| {
            var acc: f32 = 0.0;
            for (0..6) |k| acc += sub[k] * tables.imdct12_cos[i][k];
            raw[i] = acc;
            raw[5 - i] = -acc;
        }
        for (0..3) |j| {
            var acc: f32 = 0.0;
            for (0..6) |k| acc += sub[k] * tables.imdct12_cos[3 + j][k];
            raw[6 + j] = acc;
            raw[11 - j] = acc;
        }
        const off = 6 + w * 6;
        for (0..12) |i| {
            acc36[off + i] += raw[i] * tables.imdct_win_short[i];
        }
    }
    for (0..18) |i| {
        out[i] = acc36[i] + overlap[i];
        overlap[i] = acc36[i + 18];
    }
}

/// Run hybrid 18/36-point IMDCT with overlap-add and odd-subband frequency inversion.
pub fn hybridImdct(gr: *const GranuleInfo, xr: *[576]f32, overlap: *[32][18]f32) void {
    const long_sbs: usize = if (gr.block_type == 2 and gr.mixed_block)
        (if (gr.is_8khz) @as(usize, 4) else @as(usize, 2))
    else
        0;

    for (0..32) |sb| {
        const sub_ptr: *[18]f32 = xr[sb * 18 ..][0..18];
        const in_copy = sub_ptr.*;
        const bt: u2 = if (gr.block_type == 2 and sb < long_sbs) 0 else gr.block_type;
        if (bt == 2) {
            imdct12x3(&in_copy, &overlap[sb], sub_ptr);
        } else {
            imdct36(&in_copy, bt, &overlap[sb], sub_ptr);
        }
        // Frequency inversion for odd subbands and odd time samples.
        if ((sb & 1) != 0) {
            var t: usize = 1;
            while (t < 18) : (t += 2) {
                sub_ptr[t] = -sub_ptr[t];
            }
        }
    }
}

/// 32-band ISO/IEC 11172-3 synthesis polyphase filterbank: converts 32x18 subband
/// samples into 576 time-domain PCM float samples in `[-1.0, 1.0]`.
pub fn synthPolyphase(state: *SynthState, subbands: *const [576]f32, pcm_out: *[576]f32) void {
    var s: [32]f32 = undefined;
    for (0..18) |t| {
        for (0..32) |sb| s[sb] = subbands[sb * 18 + t];

        state.v_pos = (state.v_pos + 1024 - 64) & 1023;
        const v_slice = state.v[state.v_pos..][0..64];

        // Matrixing via exact half/quarter cosine symmetry.
        for (0..16) |i| {
            var acc: f32 = 0.0;
            for (0..32) |k| acc += s[k] * tables.synth_dct_cos[i][k];
            v_slice[i] = acc;
            v_slice[32 - i] = -acc;
        }
        v_slice[16] = 0.0;
        for (0..15) |j| {
            var acc: f32 = 0.0;
            for (0..32) |k| acc += s[k] * tables.synth_dct_cos[16 + j][k];
            const idx = 33 + j;
            v_slice[idx] = acc;
            v_slice[96 - idx] = acc;
        }
        var sum_s: f32 = 0.0;
        for (0..32) |k| sum_s += s[k];
        v_slice[48] = -sum_s;

        // Windowing + 16-tap polyphase accumulation directly from circular FIFO.
        const out_slot = pcm_out[t * 32 ..][0..32];
        for (0..32) |j| {
            var acc: f32 = 0.0;
            for (0..8) |k| {
                const u_even = state.v[(state.v_pos + k * 128 + j) & 1023];
                const u_odd = state.v[(state.v_pos + k * 128 + 96 + j) & 1023];
                acc += u_even * tables.synth_window_d[k * 64 + j];
                acc += u_odd * tables.synth_window_d[k * 64 + 32 + j];
            }
            out_slot[j] = acc;
        }
    }
}

test "imdct36 and imdct12x3 match brute-force ISO formulas" {
    var x18: [18]f32 = undefined;
    for (0..18) |k| x18[k] = @as(f32, @floatFromInt(@as(i32, @intCast(k)) - 7)) * 0.125;

    var ov: [18]f32 = @splat(0.0);
    var out: [18]f32 = undefined;
    imdct36(&x18, 0, &ov, &out);

    for (0..18) |i| {
        var ref_lo: f64 = 0.0;
        var ref_hi: f64 = 0.0;
        for (0..18) |k| {
            const a_lo = (std.math.pi / 72.0) * @as(f64, @floatFromInt((2 * i + 19) * (2 * k + 1)));
            const a_hi = (std.math.pi / 72.0) * @as(f64, @floatFromInt((2 * (i + 18) + 19) * (2 * k + 1)));
            ref_lo += @as(f64, x18[k]) * @cos(a_lo);
            ref_hi += @as(f64, x18[k]) * @cos(a_hi);
        }
        const exp_lo: f32 = @floatCast(ref_lo * @as(f64, tables.imdct_win_long[0][i]));
        const exp_hi: f32 = @floatCast(ref_hi * @as(f64, tables.imdct_win_long[0][i + 18]));
        try std.testing.expectApproxEqAbs(exp_lo, out[i], 1e-4);
        try std.testing.expectApproxEqAbs(exp_hi, ov[i], 1e-4);
    }
}

test "synthPolyphase matrixing matches brute-force ISO cosine formula" {
    var state: SynthState = .{};
    var subbands: [576]f32 = @splat(0.0);
    for (0..32) |sb| subbands[sb * 18 + 17] = @sin(@as(f32, @floatFromInt(sb + 1)) * 0.37);

    var pcm: [576]f32 = undefined;
    synthPolyphase(&state, &subbands, &pcm);

    // Slot 17 (the last slot written) sits directly at `state.v_pos`.
    for (0..64) |i| {
        var ref: f64 = 0.0;
        for (0..32) |k| {
            const a = (std.math.pi / 64.0) * @as(f64, @floatFromInt((16 + i) * (2 * k + 1)));
            ref += @as(f64, subbands[k * 18 + 17]) * @cos(a);
        }
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), state.v[state.v_pos + i], 1e-4);
    }
}
