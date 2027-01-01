//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding DSD (DSF & DSDIFF/DFF) demuxer and streamer for
//! `bsikar/ra8-dap-ereader` (`/MUSIC/*.DSF`, `/MUSIC/*.DFF`).
//!
//! Supports:
//! - Sony DSF (`"DSD "` / `"fmt "` / `"data"` chunks, block-interleaved 4096 B/ch,
//!   LSB-first or MSB-first bit ordering, optional trailing ID3v2 pointer).
//! - Philips DSDIFF/DFF (`"FRM8"` / `"DSD "` / `"FVER"` / `"PROP"` / `"FS  "` /
//!   `"CHNL"` / `"CMPR"` / `"DSD "` chunks, byte-interleaved MSB-first).
//! - DSD64 (2.8224 MHz), DSD128 (5.6448 MHz), DSD256 (11.2896 MHz), DSD512 (22.5792 MHz).
//! - Output modes:
//!   - DoP v1.1 (alternating `0x05`/`0xFA` markers packed into 24-bit PCM left-justified
//!     into 32-bit `PcmFrameI32` words for `PcmStagingRing` at 176.4/352.8/705.6 kHz).
//!   - Native DSD (32-bit raw 1-bit stream words per channel for ES9039Q2M `.dsd_native`).
//!   - PCM decimation fallback (64x..512x decimation to 44.1 kHz stereo PCM).

const std = @import("std");
const wav_parser = @import("wav_parser.zig");
const audio_dsp_pro = @import("audio_dsp_pro.zig");

pub const PcmFrameI32 = wav_parser.PcmFrameI32;

pub const dsd64_rate_hz: u32 = 2_822_400;
pub const dsd128_rate_hz: u32 = 5_644_800;
pub const dsd256_rate_hz: u32 = 11_289_600;
pub const dsd512_rate_hz: u32 = 22_579_200;

pub const DsdError = error{
    TooShort,
    InvalidMagic,
    InvalidChunk,
    UnsupportedChannels,
    UnsupportedSampleRate,
    UnsupportedCompression,
    UnsupportedBitDepth,
    InvalidBlockSize,
    MissingDataChunk,
    TruncatedData,
    UnsupportedDopRate,
};

pub const DsdContainer = enum(u8) {
    dsf = 0,
    dff = 1,
};

pub const DsdRate = enum(u8) {
    dsd64 = 1,
    dsd128 = 2,
    dsd256 = 3,
    dsd512 = 4,

    pub fn fromSampleRateHz(hz: u32) ?DsdRate {
        return switch (hz) {
            dsd64_rate_hz => .dsd64,
            dsd128_rate_hz => .dsd128,
            dsd256_rate_hz => .dsd256,
            dsd512_rate_hz => .dsd512,
            else => null,
        };
    }

    pub fn sampleRateHz(self: DsdRate) u32 {
        return switch (self) {
            .dsd64 => dsd64_rate_hz,
            .dsd128 => dsd128_rate_hz,
            .dsd256 => dsd256_rate_hz,
            .dsd512 => dsd512_rate_hz,
        };
    }

    pub fn dopCarrierRateHz(self: DsdRate) ?u32 {
        return switch (self) {
            .dsd64 => 176_400,
            .dsd128 => 352_800,
            .dsd256 => 705_600,
            .dsd512 => null,
        };
    }

    pub fn nativeWordRateHz(self: DsdRate) u32 {
        return self.sampleRateHz() / 32;
    }

    pub fn toDacSampleRate(self: DsdRate) audio_dsp_pro.DacSampleRate {
        return switch (self) {
            .dsd64 => .dsd64,
            .dsd128 => .dsd128,
            .dsd256 => .dsd256,
            .dsd512 => .dsd512,
        };
    }
};

pub const DsdOutputMode = enum(u8) {
    pcm_decimate = 0,
    dop = 1,
    native = 2,

    pub fn toDacInputMode(self: DsdOutputMode) audio_dsp_pro.DacInputMode {
        return switch (self) {
            .dop => .dop,
            .native => .dsd_native,
            .pcm_decimate => .i2s_pcm,
        };
    }
};

pub const DsdInfo = struct {
    container: DsdContainer,
    rate: DsdRate,
    sample_rate_hz: u32,
    channels: u8,
    lsb_first: bool,
    block_size_per_channel: u32,
    total_bits_per_channel: u64,
    data_offset: usize,
    data_len: usize,
    id3_offset: u64 = 0,

    pub fn totalBytesPerChannel(self: DsdInfo) u64 {
        return self.total_bits_per_channel / 8;
    }

    pub fn durationMs(self: DsdInfo) u32 {
        if (self.sample_rate_hz == 0) return 0;
        const ms: u64 = (self.total_bits_per_channel * 1000) / @as(u64, self.sample_rate_hz);
        return @intCast(@min(ms, std.math.maxInt(u32)));
    }

    pub fn bitrateKbps(self: DsdInfo) u32 {
        const bps: u64 = @as(u64, self.sample_rate_hz) * @as(u64, self.channels);
        return @intCast(@min(bps / 1000, std.math.maxInt(u32)));
    }

    pub fn preferredOutputMode(self: DsdInfo) DsdOutputMode {
        return if (self.rate == .dsd512) .native else .dop;
    }

    pub fn ringFrameRateHz(self: DsdInfo, mode: DsdOutputMode) u32 {
        return switch (mode) {
            .dop => self.rate.dopCarrierRateHz() orelse self.rate.nativeWordRateHz(),
            .native => self.rate.nativeWordRateHz(),
            .pcm_decimate => 44_100,
        };
    }
};

pub fn isDsf(bytes: []const u8) bool {
    return bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "DSD ");
}

pub fn isDff(bytes: []const u8) bool {
    return bytes.len >= 16 and std.mem.eql(u8, bytes[0..4], "FRM8") and std.mem.eql(u8, bytes[12..16], "DSD ");
}

pub fn isDsd(bytes: []const u8) bool {
    return isDsf(bytes) or isDff(bytes);
}

pub fn parseDsfHeader(bytes: []const u8) DsdError!DsdInfo {
    if (bytes.len < 92) return error.TooShort;
    if (!std.mem.eql(u8, bytes[0..4], "DSD ")) return error.InvalidMagic;
    const dsd_chunk_size = std.mem.readInt(u64, bytes[4..12], .little);
    if (dsd_chunk_size < 28 or dsd_chunk_size > bytes.len) return error.InvalidChunk;
    const id3_ptr = std.mem.readInt(u64, bytes[20..28], .little);

    const fmt_off: usize = @intCast(dsd_chunk_size);
    if (fmt_off + 52 > bytes.len) return error.TooShort;
    if (!std.mem.eql(u8, bytes[fmt_off .. fmt_off + 4], "fmt ")) return error.InvalidChunk;
    const fmt_size = std.mem.readInt(u64, bytes[fmt_off + 4 ..][0..8], .little);
    if (fmt_size < 52 or fmt_off + fmt_size > bytes.len) return error.InvalidChunk;

    const fmt_id = std.mem.readInt(u32, bytes[fmt_off + 16 ..][0..4], .little);
    if (fmt_id != 0) return error.UnsupportedCompression;
    const ch_num = std.mem.readInt(u32, bytes[fmt_off + 24 ..][0..4], .little);
    if (ch_num < 1 or ch_num > 2) return error.UnsupportedChannels;
    const sr = std.mem.readInt(u32, bytes[fmt_off + 28 ..][0..4], .little);
    const rate = DsdRate.fromSampleRateHz(sr) orelse return error.UnsupportedSampleRate;
    const bits_per_sample = std.mem.readInt(u32, bytes[fmt_off + 32 ..][0..4], .little);
    if (bits_per_sample != 1 and bits_per_sample != 8) return error.UnsupportedBitDepth;
    const sample_count = std.mem.readInt(u64, bytes[fmt_off + 36 ..][0..8], .little);
    const block_size = std.mem.readInt(u32, bytes[fmt_off + 44 ..][0..4], .little);
    if (block_size == 0 or block_size > 65_536) return error.InvalidBlockSize;

    const data_chunk_off: usize = fmt_off + @as(usize, @intCast(fmt_size));
    if (data_chunk_off + 12 > bytes.len) return error.MissingDataChunk;
    if (!std.mem.eql(u8, bytes[data_chunk_off .. data_chunk_off + 4], "data")) return error.MissingDataChunk;
    const data_chunk_size = std.mem.readInt(u64, bytes[data_chunk_off + 4 ..][0..8], .little);
    if (data_chunk_size < 12) return error.InvalidChunk;
    const data_off = data_chunk_off + 12;
    const declared_data_len: usize = @intCast(@min(data_chunk_size - 12, @as(u64, std.math.maxInt(usize))));
    const avail_len = @min(declared_data_len, bytes.len -| data_off);
    const max_bits: u64 = (@as(u64, avail_len) / ch_num) * 8;
    const total_bits = if (sample_count > 0) @min(sample_count, max_bits) else max_bits;

    return .{
        .container = .dsf,
        .rate = rate,
        .sample_rate_hz = sr,
        .channels = @intCast(ch_num),
        .lsb_first = (bits_per_sample == 1),
        .block_size_per_channel = block_size,
        .total_bits_per_channel = total_bits,
        .data_offset = data_off,
        .data_len = avail_len,
        .id3_offset = id3_ptr,
    };
}

pub fn parseDffHeader(bytes: []const u8) DsdError!DsdInfo {
    if (bytes.len < 32) return error.TooShort;
    if (!isDff(bytes)) return error.InvalidMagic;
    const form_size = std.mem.readInt(u64, bytes[4..12], .big);
    const form_end: usize = @intCast(@min(12 +| form_size, @as(u64, bytes.len)));

    var sample_rate_hz: u32 = 0;
    var channels: u8 = 0;
    var compressed = false;
    var data_off: usize = 0;
    var data_len: usize = 0;

    var pos: usize = 16;
    while (pos + 12 <= form_end) {
        const id = bytes[pos .. pos + 4];
        const sz_u64 = std.mem.readInt(u64, bytes[pos + 4 ..][0..8], .big);
        const body_off = pos + 12;
        if (sz_u64 > form_end - body_off) break;
        const sz: usize = @intCast(sz_u64);
        const body = bytes[body_off .. body_off + sz];

        if (std.mem.eql(u8, id, "PROP") and sz >= 4 and std.mem.eql(u8, body[0..4], "SND ")) {
            var ppos: usize = 4;
            while (ppos + 12 <= body.len) {
                const sub_id = body[ppos .. ppos + 4];
                const sub_sz_u64 = std.mem.readInt(u64, body[ppos + 4 ..][0..8], .big);
                const sub_off = ppos + 12;
                if (sub_sz_u64 > body.len - sub_off) break;
                const sub_sz: usize = @intCast(sub_sz_u64);
                const sub = body[sub_off .. sub_off + sub_sz];
                if (std.mem.eql(u8, sub_id, "FS  ") and sub.len >= 4) {
                    sample_rate_hz = std.mem.readInt(u32, sub[0..4], .big);
                } else if (std.mem.eql(u8, sub_id, "CHNL") and sub.len >= 2) {
                    const ch = std.mem.readInt(u16, sub[0..2], .big);
                    if (ch >= 1 and ch <= 2) channels = @intCast(ch);
                } else if (std.mem.eql(u8, sub_id, "CMPR") and sub.len >= 4) {
                    compressed = !std.mem.eql(u8, sub[0..4], "DSD ");
                }
                ppos = sub_off + sub_sz + (sub_sz & 1);
            }
        } else if (std.mem.eql(u8, id, "DSD ")) {
            data_off = body_off;
            data_len = sz;
            break;
        }
        pos = body_off + sz + (sz & 1);
    }

    if (compressed) return error.UnsupportedCompression;
    if (channels < 1 or channels > 2) return error.UnsupportedChannels;
    const rate = DsdRate.fromSampleRateHz(sample_rate_hz) orelse return error.UnsupportedSampleRate;
    if (data_off == 0 or data_len == 0) return error.MissingDataChunk;

    const total_bits: u64 = (@as(u64, data_len) / channels) * 8;
    return .{
        .container = .dff,
        .rate = rate,
        .sample_rate_hz = sample_rate_hz,
        .channels = channels,
        .lsb_first = false,
        .block_size_per_channel = 1,
        .total_bits_per_channel = total_bits,
        .data_offset = data_off,
        .data_len = data_len,
    };
}

pub fn parseDsdHeader(bytes: []const u8) DsdError!DsdInfo {
    if (isDsf(bytes)) return parseDsfHeader(bytes);
    if (isDff(bytes)) return parseDffHeader(bytes);
    return error.InvalidMagic;
}

inline fn maybeReverseByte(b: u8, lsb_first: bool) u8 {
    return if (lsb_first) @bitReverse(b) else b;
}

pub const Decoder = struct {
    info: DsdInfo,
    file: []const u8,
    mode: DsdOutputMode,
    byte_cursor: u64 = 0,
    dop_marker_toggle: bool = false,

    pub fn initInPlace(self: *Decoder, file: []const u8, mode_opt: ?DsdOutputMode) DsdError!void {
        const info = try parseDsdHeader(file);
        const mode = mode_opt orelse info.preferredOutputMode();
        if (mode == .dop and info.rate == .dsd512) return error.UnsupportedDopRate;
        self.info = info;
        self.file = file;
        self.mode = mode;
        self.byte_cursor = 0;
        self.dop_marker_toggle = false;
    }

    pub fn init(file: []const u8, mode_opt: ?DsdOutputMode) DsdError!Decoder {
        var dec: Decoder = undefined;
        try dec.initInPlace(file, mode_opt);
        return dec;
    }

    pub fn rewind(self: *Decoder) void {
        self.byte_cursor = 0;
        self.dop_marker_toggle = false;
    }

    pub fn seekMs(self: *Decoder, target_ms: u32) void {
        const target_bits: u64 = (@as(u64, target_ms) * @as(u64, self.info.sample_rate_hz)) / 1000;
        var target_bytes = target_bits / 8;
        target_bytes &= ~@as(u64, 3);
        self.byte_cursor = @min(target_bytes, self.info.totalBytesPerChannel());
        self.dop_marker_toggle = false;
    }

    pub fn currentFrameCursor(self: *const Decoder) u64 {
        return switch (self.mode) {
            .dop => self.byte_cursor / 2,
            .native => self.byte_cursor / 4,
            .pcm_decimate => self.byte_cursor / 8,
        };
    }

    fn readChannelByteMsb(self: *const Decoder, ch: u8, ch_byte_idx: u64) ?u8 {
        if (ch_byte_idx >= self.info.totalBytesPerChannel()) return null;
        const eff_ch: usize = if (ch < self.info.channels) ch else 0;
        const rel: u64 = switch (self.info.container) {
            .dsf => blk: {
                const blk_sz: u64 = self.info.block_size_per_channel;
                const blk_idx = ch_byte_idx / blk_sz;
                const in_blk = ch_byte_idx % blk_sz;
                break :blk blk_idx * blk_sz * self.info.channels + @as(u64, eff_ch) * blk_sz + in_blk;
            },
            .dff => ch_byte_idx * self.info.channels + @as(u64, eff_ch),
        };
        if (rel >= self.info.data_len) return null;
        const abs = self.info.data_offset + @as(usize, @intCast(rel));
        if (abs >= self.file.len) return null;
        return maybeReverseByte(self.file[abs], self.info.lsb_first);
    }

    pub fn readFramesI32(self: *Decoder, out: []PcmFrameI32) usize {
        var n: usize = 0;
        const total_b = self.info.totalBytesPerChannel();
        switch (self.mode) {
            .dop => {
                while (n < out.len and self.byte_cursor + 2 <= total_b) {
                    const l0 = self.readChannelByteMsb(0, self.byte_cursor) orelse break;
                    const l1 = self.readChannelByteMsb(0, self.byte_cursor + 1) orelse break;
                    const r0 = self.readChannelByteMsb(1, self.byte_cursor) orelse break;
                    const r1 = self.readChannelByteMsb(1, self.byte_cursor + 1) orelse break;
                    const marker: u32 = if (self.dop_marker_toggle) 0xFA else 0x05;
                    self.dop_marker_toggle = !self.dop_marker_toggle;
                    const lw: u32 = (marker << 24) | (@as(u32, l0) << 16) | (@as(u32, l1) << 8);
                    const rw: u32 = (marker << 24) | (@as(u32, r0) << 16) | (@as(u32, r1) << 8);
                    out[n] = .{ .left = @bitCast(lw), .right = @bitCast(rw) };
                    self.byte_cursor += 2;
                    n += 1;
                }
            },
            .native => {
                while (n < out.len and self.byte_cursor + 4 <= total_b) {
                    var lw: u32 = 0;
                    var rw: u32 = 0;
                    var ok = true;
                    for (0..4) |bi| {
                        const lb = self.readChannelByteMsb(0, self.byte_cursor + bi) orelse {
                            ok = false;
                            break;
                        };
                        const rb = self.readChannelByteMsb(1, self.byte_cursor + bi) orelse {
                            ok = false;
                            break;
                        };
                        lw = (lw << 8) | lb;
                        rw = (rw << 8) | rb;
                    }
                    if (!ok) break;
                    out[n] = .{ .left = @bitCast(lw), .right = @bitCast(rw) };
                    self.byte_cursor += 4;
                    n += 1;
                }
            },
            .pcm_decimate => {
                const dec_bytes: u64 = switch (self.info.rate) {
                    .dsd64 => 8,
                    .dsd128 => 16,
                    .dsd256 => 32,
                    .dsd512 => 64,
                };
                const total_bits_i32: i32 = @intCast(dec_bytes * 8);
                const scale: i32 = @divTrunc(std.math.maxInt(i32) / 2, total_bits_i32);
                while (n < out.len and self.byte_cursor + dec_bytes <= total_b) {
                    var l_ones: i32 = 0;
                    var r_ones: i32 = 0;
                    var ok = true;
                    for (0..@as(usize, @intCast(dec_bytes))) |bi| {
                        const lb = self.readChannelByteMsb(0, self.byte_cursor + bi) orelse {
                            ok = false;
                            break;
                        };
                        const rb = self.readChannelByteMsb(1, self.byte_cursor + bi) orelse {
                            ok = false;
                            break;
                        };
                        l_ones += @as(i32, @popCount(lb));
                        r_ones += @as(i32, @popCount(rb));
                    }
                    if (!ok) break;
                    out[n] = .{
                        .left = (l_ones * 2 - total_bits_i32) * scale,
                        .right = (r_ones * 2 - total_bits_i32) * scale,
                    };
                    self.byte_cursor += dec_bytes;
                    n += 1;
                }
            },
        }
        return n;
    }
};

fn buildTestDsf(buf: []u8, sr: u32, blk_sz: u32, l_fill: u8, r_fill: u8) []const u8 {
    const data_len: usize = @as(usize, blk_sz) * 2;
    const total = 28 + 52 + 12 + data_len;
    @memset(buf[0..total], 0);
    @memcpy(buf[0..4], "DSD ");
    std.mem.writeInt(u64, buf[4..12], 28, .little);
    std.mem.writeInt(u64, buf[12..20], total, .little);
    @memcpy(buf[28..32], "fmt ");
    std.mem.writeInt(u64, buf[32..40], 52, .little);
    std.mem.writeInt(u32, buf[40..44], 1, .little);
    std.mem.writeInt(u32, buf[48..52], 2, .little);
    std.mem.writeInt(u32, buf[52..56], 2, .little);
    std.mem.writeInt(u32, buf[56..60], sr, .little);
    std.mem.writeInt(u32, buf[60..64], 1, .little);
    std.mem.writeInt(u64, buf[64..72], @as(u64, blk_sz) * 8, .little);
    std.mem.writeInt(u32, buf[72..76], blk_sz, .little);
    @memcpy(buf[80..84], "data");
    std.mem.writeInt(u64, buf[84..92], 12 + data_len, .little);
    @memset(buf[92 .. 92 + blk_sz], l_fill);
    @memset(buf[92 + blk_sz .. 92 + data_len], r_fill);
    return buf[0..total];
}

fn buildTestDff(buf: []u8, sr: u32, payload_pairs: usize) []const u8 {
    const prop_body: usize = 50;
    const dsd_body: usize = payload_pairs * 2;
    const form_body: usize = 4 + (12 + prop_body) + (12 + dsd_body);
    const total: usize = 12 + form_body;
    @memset(buf[0..total], 0);
    @memcpy(buf[0..4], "FRM8");
    std.mem.writeInt(u64, buf[4..12], form_body, .big);
    @memcpy(buf[12..16], "DSD ");
    var p: usize = 16;
    @memcpy(buf[p .. p + 4], "PROP");
    std.mem.writeInt(u64, buf[p + 4 ..][0..8], prop_body, .big);
    p += 12;
    @memcpy(buf[p .. p + 4], "SND ");
    p += 4;
    @memcpy(buf[p .. p + 4], "FS  ");
    std.mem.writeInt(u64, buf[p + 4 ..][0..8], 4, .big);
    std.mem.writeInt(u32, buf[p + 12 ..][0..4], sr, .big);
    p += 16;
    @memcpy(buf[p .. p + 4], "CHNL");
    std.mem.writeInt(u64, buf[p + 4 ..][0..8], 2, .big);
    std.mem.writeInt(u16, buf[p + 12 ..][0..2], 2, .big);
    p += 14;
    @memcpy(buf[p .. p + 4], "CMPR");
    std.mem.writeInt(u64, buf[p + 4 ..][0..8], 4, .big);
    @memcpy(buf[p + 12 ..][0..4], "DSD ");
    p += 16;
    @memcpy(buf[p .. p + 4], "DSD ");
    std.mem.writeInt(u64, buf[p + 4 ..][0..8], dsd_body, .big);
    p += 12;
    for (0..payload_pairs) |i| {
        buf[p + i * 2] = 0xAA;
        buf[p + i * 2 + 1] = 0x55;
    }
    return buf[0..total];
}

test "DSF parser and DoP v1.1 / Native / PCM streaming demuxer" {
    var raw: [512]u8 = undefined;
    const dsf = buildTestDsf(&raw, dsd64_rate_hz, 64, 0x80, 0x01);
    try std.testing.expect(isDsf(dsf));
    const info = try parseDsdHeader(dsf);
    try std.testing.expectEqual(DsdContainer.dsf, info.container);
    try std.testing.expectEqual(DsdRate.dsd64, info.rate);
    try std.testing.expectEqual(@as(u8, 2), info.channels);
    try std.testing.expectEqual(@as(u32, 5644), info.bitrateKbps());
    try std.testing.expectEqual(@as(u32, 176_400), info.ringFrameRateHz(.dop));

    var dec = try Decoder.init(dsf, .dop);
    var out: [8]PcmFrameI32 = undefined;
    const got = dec.readFramesI32(&out);
    try std.testing.expectEqual(@as(usize, 8), got);
    try std.testing.expectEqual(@as(u32, 0x0501_0100), @as(u32, @bitCast(out[0].left)));
    try std.testing.expectEqual(@as(u32, 0x0580_8000), @as(u32, @bitCast(out[0].right)));
    try std.testing.expectEqual(@as(u32, 0xFA01_0100), @as(u32, @bitCast(out[1].left)));
    try std.testing.expectEqual(@as(u32, 0xFA80_8000), @as(u32, @bitCast(out[1].right)));

    var ndec = try Decoder.init(dsf, .native);
    const ngot = ndec.readFramesI32(&out);
    try std.testing.expectEqual(@as(usize, 8), ngot);
    try std.testing.expectEqual(@as(u32, 0x0101_0101), @as(u32, @bitCast(out[0].left)));
    try std.testing.expectEqual(@as(u32, 0x8080_8080), @as(u32, @bitCast(out[0].right)));
}

test "DFF/DSDIFF parser supports DSD512 native mode and rejects DSD512 DoP" {
    var raw: [512]u8 = undefined;
    const dff = buildTestDff(&raw, dsd512_rate_hz, 32);
    try std.testing.expect(isDff(dff));
    const info = try parseDsdHeader(dff);
    try std.testing.expectEqual(DsdContainer.dff, info.container);
    try std.testing.expectEqual(DsdRate.dsd512, info.rate);
    try std.testing.expectEqual(DsdOutputMode.native, info.preferredOutputMode());
    try std.testing.expectError(DsdError.UnsupportedDopRate, Decoder.init(dff, .dop));

    var dec = try Decoder.init(dff, null);
    var out: [4]PcmFrameI32 = undefined;
    const got = dec.readFramesI32(&out);
    try std.testing.expectEqual(@as(usize, 4), got);
    try std.testing.expectEqual(@as(u32, 0xAAAA_AAAA), @as(u32, @bitCast(out[0].left)));
    try std.testing.expectEqual(@as(u32, 0x5555_5555), @as(u32, @bitCast(out[0].right)));
}
