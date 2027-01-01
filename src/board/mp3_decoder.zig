//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding MPEG-1 / MPEG-2 / MPEG-2.5 Layer III (MP3) decoder for
//! `bsikar/ra8-dap-ereader` (`/MUSIC/*.MP3` -> CPU0 decode -> `PcmStagingRing`
//! -> CPU1 SSIE1 -> ES9039Q2M).
//!
//! Supports:
//! - ID3v2 tag skipping (synchsafe 28-bit size, optional footer, stacked tags)
//!   and ID3v1 128-byte tail detection.
//! - MPEG-1 (32/44.1/48 kHz), MPEG-2 (16/22.05/24 kHz), MPEG-2.5 (8/11.025/12 kHz)
//!   Layer III frame sync & header validation (all bitrates, mono/stereo/joint/dual,
//!   padding, CRC flag, emphasis).
//! - Xing / Info / LAME (encoder delay & padding) and VBRI VBR header parsing
//!   with accurate total frames, total bytes, duration_ms, and 100-entry seek TOC.
//! - Full Layer III decode pipeline: bounded static bit reservoir (2560 B),
//!   side info, scalefactors (MPEG-1 `scfsi` + MPEG-2/2.5 LSF), ISO/IEC 11172-3
//!   Huffman decoding (big_values + count1 A/B), requantization, MS & intensity
//!   stereo, short-block reordering, antialias butterflies, 18/36-point IMDCT +
//!   overlap-add, and 32-band synthesis polyphase filterbank.
//! - Caller-owned `Decoder` (38640 B, zero static `.bss`) emitting `PcmFrameI32`,
//!   `PcmFrameI16`, and interleaved `u32` words for `PcmStagingRing.writePcmWords`.

const std = @import("std");
const wav_parser = @import("wav_parser.zig");
const tables = @import("mp3_tables.zig");
const synth = @import("mp3_synth.zig");

pub const PcmFrameI32 = wav_parser.PcmFrameI32;

pub const PcmFrameI16 = struct {
    left: i16,
    right: i16,
};

pub const max_samples_per_frame: usize = 1152;
pub const max_reservoir_back: usize = 511;
pub const reservoir_buf_size: usize = 2560;

pub const Mp3Error = error{
    TooShort,
    NoSync,
    InvalidHeader,
    UnsupportedLayer,
    UnsupportedFreeBitrate,
    InvalidSideInfo,
    CorruptFrame,
    Truncated,
};

pub const MpegVersion = enum(u2) {
    mpeg2_5 = 0,
    mpeg2 = 2,
    mpeg1 = 3,

    pub fn isMpeg1(self: MpegVersion) bool {
        return self == .mpeg1;
    }

    pub fn tableRow(self: MpegVersion) usize {
        return switch (self) {
            .mpeg1 => 0,
            .mpeg2 => 1,
            .mpeg2_5 => 2,
        };
    }
};

pub const ChannelMode = enum(u2) {
    stereo = 0,
    joint_stereo = 1,
    dual_channel = 2,
    mono = 3,
};

pub const VbrTagType = enum {
    none,
    xing,
    info,
    vbri,
};

pub const FrameHeader = struct {
    version: MpegVersion,
    has_crc: bool,
    bitrate_kbps: u16,
    sample_rate_hz: u32,
    sr_code: u2,
    padding: bool,
    private_bit: bool,
    channel_mode: ChannelMode,
    mode_ext: u2,
    copyright: bool,
    original: bool,
    emphasis: u2,
    frame_bytes: u16,
    samples_per_frame: u16,
    side_info_bytes: u8,

    pub fn channels(self: FrameHeader) u8 {
        return if (self.channel_mode == .mono) 1 else 2;
    }

    pub fn granules(self: FrameHeader) u8 {
        return if (self.version == .mpeg1) 2 else 1;
    }

    pub fn msStereo(self: FrameHeader) bool {
        return self.channel_mode == .joint_stereo and (self.mode_ext & 2) != 0;
    }

    pub fn intensityStereo(self: FrameHeader) bool {
        return self.channel_mode == .joint_stereo and (self.mode_ext & 1) != 0;
    }

    pub fn sfbSrIndex(self: FrameHeader) u4 {
        return @intCast(self.version.tableRow() * 3 + self.sr_code);
    }

    pub fn headerAndCrcBytes(self: FrameHeader) usize {
        return if (self.has_crc) 6 else 4;
    }

    pub fn mainDataOffset(self: FrameHeader) usize {
        return self.headerAndCrcBytes() + self.side_info_bytes;
    }
};

pub const VbrInfo = struct {
    tag_type: VbrTagType = .none,
    has_frames: bool = false,
    total_frames: u32 = 0,
    has_bytes: bool = false,
    total_bytes: u32 = 0,
    has_toc: bool = false,
    toc: [100]u8 = @splat(0),
    quality: u32 = 0,
    has_lame: bool = false,
    encoder_delay: u16 = 0,
    encoder_padding: u16 = 0,
};

pub const Mp3Info = struct {
    first_frame: FrameHeader,
    vbr: VbrInfo = .{},
    id3v2_size: usize = 0,
    has_id3v1: bool = false,
    /// Byte offset of first audio frame (past ID3v2 and past any Xing/Info/VBRI header frame).
    audio_offset: usize = 0,
    /// Exclusive byte offset of audio data end (excluding trailing ID3v1 tag).
    audio_end: usize = 0,

    pub fn sampleRateHz(self: Mp3Info) u32 {
        return self.first_frame.sample_rate_hz;
    }

    pub fn channels(self: Mp3Info) u8 {
        return self.first_frame.channels();
    }

    pub fn audioBytes(self: Mp3Info) usize {
        return if (self.audio_end > self.audio_offset) self.audio_end - self.audio_offset else 0;
    }

    pub fn averageBitrateKbps(self: Mp3Info) u32 {
        const dur = self.durationMs();
        if (dur > 0 and self.audioBytes() > 0) {
            const kbps: u64 = (@as(u64, self.audioBytes()) * 8) / @as(u64, dur);
            if (kbps > 0) return @intCast(@min(kbps, std.math.maxInt(u32)));
        }
        return self.first_frame.bitrate_kbps;
    }

    pub fn totalSamples(self: Mp3Info) u64 {
        const spf: u64 = self.first_frame.samples_per_frame;
        if (self.vbr.has_frames and self.vbr.total_frames > 0) {
            var total = @as(u64, self.vbr.total_frames) * spf;
            const trim: u64 = @as(u64, self.vbr.encoder_delay) + @as(u64, self.vbr.encoder_padding);
            if (self.vbr.has_lame and total > trim) total -= trim;
            return total;
        }
        const fb: u64 = self.first_frame.frame_bytes;
        if (fb == 0) return 0;
        return (@as(u64, self.audioBytes()) / fb) * spf;
    }

    pub fn durationMs(self: Mp3Info) u32 {
        const sr = self.first_frame.sample_rate_hz;
        if (sr == 0) return 0;
        const ms = (self.totalSamples() * 1000) / sr;
        return @intCast(@min(ms, std.math.maxInt(u32)));
    }

    /// Compute estimated byte offset inside the MP3 file for `target_ms` using
    /// the VBR seek TOC (interpolated) when available, else linear CBR ratio.
    pub fn seekByteOffset(self: Mp3Info, target_ms: u32) usize {
        const dur = self.durationMs();
        if (dur == 0 or target_ms == 0) return self.audio_offset;
        if (target_ms >= dur) return self.audio_end;

        const span = self.audioBytes();
        if (span == 0) return self.audio_offset;

        if (self.vbr.has_toc) {
            // Percent in fixed-point 0..10000 (100.00%).
            const pct100: u64 = (@as(u64, target_ms) * 10_000) / dur;
            const idx: usize = @intCast(@min(pct100 / 100, 99));
            const frac: u64 = pct100 % 100;
            const fa: u64 = self.vbr.toc[idx];
            const fb: u64 = if (idx < 99) self.vbr.toc[idx + 1] else 256;
            const delta: u64 = fb -| fa;
            const interp: u64 = @min(fa * 100 + delta * frac, 25_600); // 0..25600
            const total_b: u64 = if (self.vbr.has_bytes and self.vbr.total_bytes > 0)
                @min(@as(u64, self.vbr.total_bytes), @as(u64, span))
            else
                span;
            const rel: usize = @intCast((interp * total_b) / 25_600);
            return @min(self.audio_offset + rel, self.audio_end);
        }

        const rel: usize = @intCast((@as(u64, target_ms) * span) / dur);
        return @min(self.audio_offset + rel, self.audio_end);
    }
};

/// Skip zero or more leading ID3v2 tags, returning the byte offset immediately after them.
pub fn skipId3v2(bytes: []const u8) Mp3Error!usize {
    var pos: usize = 0;
    while (pos + 10 <= bytes.len) {
        if (!std.mem.eql(u8, bytes[pos .. pos + 3], "ID3")) break;
        const ver_maj = bytes[pos + 3];
        const ver_min = bytes[pos + 4];
        const flags = bytes[pos + 5];
        if (ver_maj == 0xFF or ver_min == 0xFF) break;
        const b0 = bytes[pos + 6];
        const b1 = bytes[pos + 7];
        const b2 = bytes[pos + 8];
        const b3 = bytes[pos + 9];
        if (((b0 | b1 | b2 | b3) & 0x80) != 0) return Mp3Error.InvalidHeader;

        const tag_size: usize = (@as(usize, b0) << 21) |
            (@as(usize, b1) << 14) |
            (@as(usize, b2) << 7) |
            @as(usize, b3);
        const footer: usize = if ((flags & 0x10) != 0) 10 else 0;
        const total = std.math.add(usize, 10, tag_size) catch return Mp3Error.Truncated;
        const total_with_footer = std.math.add(usize, total, footer) catch return Mp3Error.Truncated;
        const next_pos = std.math.add(usize, pos, total_with_footer) catch return Mp3Error.Truncated;
        if (next_pos > bytes.len) return Mp3Error.Truncated;
        pos = next_pos;
    }
    return pos;
}

/// Parse a 4-byte MPEG Layer III frame header.
pub fn parseFrameHeader(bytes: []const u8) Mp3Error!FrameHeader {
    if (bytes.len < 4) return Mp3Error.TooShort;
    if (bytes[0] != 0xFF or (bytes[1] & 0xE0) != 0xE0) return Mp3Error.NoSync;

    const ver_bits: u2 = @truncate((bytes[1] >> 3) & 0x03);
    const version: MpegVersion = switch (ver_bits) {
        0 => .mpeg2_5,
        1 => return Mp3Error.InvalidHeader,
        2 => .mpeg2,
        3 => .mpeg1,
    };

    const layer_bits: u2 = @truncate((bytes[1] >> 1) & 0x03);
    if (layer_bits == 0) return Mp3Error.InvalidHeader;
    if (layer_bits != 1) return Mp3Error.UnsupportedLayer;

    const has_crc = (bytes[1] & 0x01) == 0;
    const br_idx: u4 = @truncate((bytes[2] >> 4) & 0x0F);
    if (br_idx == 0) return Mp3Error.UnsupportedFreeBitrate;
    if (br_idx == 15) return Mp3Error.InvalidHeader;

    const sr_code: u2 = @truncate((bytes[2] >> 2) & 0x03);
    if (sr_code == 3) return Mp3Error.InvalidHeader;

    const padding = ((bytes[2] >> 1) & 0x01) != 0;
    const private_bit = (bytes[2] & 0x01) != 0;
    const channel_mode: ChannelMode = @fromBackingInt(@intCast(@as(u2, @truncate((bytes[3] >> 6) & 0x03))));
    const mode_ext: u2 = @truncate((bytes[3] >> 4) & 0x03);
    const copyright = ((bytes[3] >> 3) & 0x01) != 0;
    const original = ((bytes[3] >> 2) & 0x01) != 0;
    const emphasis: u2 = @truncate(bytes[3] & 0x03);
    if (emphasis == 2) return Mp3Error.InvalidHeader;

    const br_row: usize = if (version == .mpeg1) 0 else 1;
    const bitrate_kbps = tables.bitrate_kbps[br_row][br_idx];
    const sample_rate_hz = tables.sample_rate_hz[version.tableRow()][sr_code];
    const coeff: u32 = if (version == .mpeg1) 144_000 else 72_000;
    const frame_bytes_u32: u32 = (coeff * @as(u32, bitrate_kbps)) / sample_rate_hz + @intFromBool(padding);
    const side_info_bytes: u8 = if (version == .mpeg1)
        (if (channel_mode == .mono) 17 else 32)
    else
        (if (channel_mode == .mono) 9 else 17);

    const min_frame: u32 = @as(u32, if (has_crc) 6 else 4) + side_info_bytes;
    if (frame_bytes_u32 < min_frame) return Mp3Error.InvalidHeader;

    return .{
        .version = version,
        .has_crc = has_crc,
        .bitrate_kbps = bitrate_kbps,
        .sample_rate_hz = sample_rate_hz,
        .sr_code = sr_code,
        .padding = padding,
        .private_bit = private_bit,
        .channel_mode = channel_mode,
        .mode_ext = mode_ext,
        .copyright = copyright,
        .original = original,
        .emphasis = emphasis,
        .frame_bytes = @intCast(frame_bytes_u32),
        .samples_per_frame = if (version == .mpeg1) 1152 else 576,
        .side_info_bytes = side_info_bytes,
    };
}

/// Inspect the first MP3 frame for a Xing, Info/LAME, or VBRI VBR header.
pub fn parseVbrHeader(frame_bytes: []const u8, hdr: FrameHeader) ?VbrInfo {
    if (frame_bytes.len < hdr.frame_bytes) return null;
    const f = frame_bytes[0..hdr.frame_bytes];

    // Check Xing / Info at main-data offset (and standard 4 + side_info_bytes fallback).
    const xing_offsets = [_]usize{ hdr.mainDataOffset(), 4 + @as(usize, hdr.side_info_bytes) };
    for (xing_offsets) |off| {
        if (off + 8 <= f.len) {
            const tag = f[off .. off + 4];
            const tag_type: VbrTagType = if (std.mem.eql(u8, tag, "Xing"))
                .xing
            else if (std.mem.eql(u8, tag, "Info"))
                .info
            else
                .none;

            if (tag_type != .none) {
                var vbr: VbrInfo = .{ .tag_type = tag_type };
                const flags = std.mem.readInt(u32, f[off + 4 ..][0..4], .big);
                var p = off + 8;
                if ((flags & 0x01) != 0 and p + 4 <= f.len) {
                    vbr.has_frames = true;
                    vbr.total_frames = std.mem.readInt(u32, f[p..][0..4], .big);
                    p += 4;
                }
                if ((flags & 0x02) != 0 and p + 4 <= f.len) {
                    vbr.has_bytes = true;
                    vbr.total_bytes = std.mem.readInt(u32, f[p..][0..4], .big);
                    p += 4;
                }
                if ((flags & 0x04) != 0 and p + 100 <= f.len) {
                    const raw_toc = f[p..][0..100];
                    var monotonic = true;
                    for (1..100) |ti| {
                        if (raw_toc[ti] < raw_toc[ti - 1]) {
                            monotonic = false;
                            break;
                        }
                    }
                    if (monotonic) {
                        vbr.has_toc = true;
                        @memcpy(&vbr.toc, raw_toc);
                    }
                    p += 100;
                }
                if ((flags & 0x08) != 0 and p + 4 <= f.len) {
                    vbr.quality = std.mem.readInt(u32, f[p..][0..4], .big);
                    p += 4;
                }
                // Optional LAME / Lavc / Lavf encoder header (delay & padding at +21..+24).
                if (p + 24 <= f.len) {
                    const enc = f[p .. p + 4];
                    if (std.mem.eql(u8, enc, "LAME") or
                        std.mem.eql(u8, enc, "Lavc") or
                        std.mem.eql(u8, enc, "Lavf"))
                    {
                        const d0 = f[p + 21];
                        const d1 = f[p + 22];
                        const d2 = f[p + 23];
                        vbr.has_lame = true;
                        vbr.encoder_delay = (@as(u16, d0) << 4) | (d1 >> 4);
                        vbr.encoder_padding = (@as(u16, d1 & 0x0F) << 8) | d2;
                    }
                }
                return vbr;
            }
        }
    }

    // Check Fraunhofer VBRI header at fixed offset 36 (4-byte header + 32 bytes).
    if (36 + 26 <= f.len and std.mem.eql(u8, f[36..40], "VBRI")) {
        var vbr: VbrInfo = .{ .tag_type = .vbri };
        vbr.quality = std.mem.readInt(u16, f[44..46], .big);
        vbr.total_bytes = std.mem.readInt(u32, f[46..50], .big);
        vbr.has_bytes = vbr.total_bytes > 0;
        vbr.total_frames = std.mem.readInt(u32, f[50..54], .big);
        vbr.has_frames = vbr.total_frames > 0;

        const toc_entries: usize = std.mem.readInt(u16, f[54..56], .big);
        const toc_scale: u64 = std.mem.readInt(u16, f[56..58], .big);
        const toc_entry_bytes: usize = std.mem.readInt(u16, f[58..60], .big);
        const toc_start: usize = 62;
        if (toc_entries > 0 and toc_scale > 0 and toc_entry_bytes >= 1 and toc_entry_bytes <= 4 and
            vbr.total_bytes > 0)
        {
            const toc_total_bytes = std.math.mul(usize, toc_entries, toc_entry_bytes) catch return vbr;
            if (toc_start + toc_total_bytes <= f.len) {
                var cum_bytes: u64 = 0;
                var prev_pct: usize = 0;
                vbr.toc[0] = 0;
                for (0..toc_entries) |e| {
                    const ep = toc_start + e * toc_entry_bytes;
                    var raw: u32 = 0;
                    for (0..toc_entry_bytes) |b| raw = (raw << 8) | f[ep + b];
                    cum_bytes += @as(u64, raw) * toc_scale;
                    const pct: usize = @min(((e + 1) * 100) / toc_entries, 99);
                    const val: u8 = @intCast(@min((cum_bytes * 256) / vbr.total_bytes, 255));
                    while (prev_pct < pct) {
                        prev_pct += 1;
                        vbr.toc[prev_pct] = val;
                    }
                }
                while (prev_pct < 99) {
                    prev_pct += 1;
                    vbr.toc[prev_pct] = vbr.toc[prev_pct - 1];
                }
                vbr.has_toc = true;
            }
        }
        return vbr;
    }

    return null;
}

fn findSync(bytes: []const u8, start: usize, end: usize) ?struct { offset: usize, hdr: FrameHeader } {
    var pos = start;
    while (pos + 4 <= end) : (pos += 1) {
        if (bytes[pos] != 0xFF or (bytes[pos + 1] & 0xE0) != 0xE0) continue;
        const hdr = parseFrameHeader(bytes[pos..end]) catch continue;
        const next_off = pos + hdr.frame_bytes;
        if (next_off + 4 <= end) {
            const next_hdr = parseFrameHeader(bytes[next_off..end]) catch continue;
            if (next_hdr.version != hdr.version or next_hdr.sample_rate_hz != hdr.sample_rate_hz) {
                continue;
            }
        } else if (next_off > end) {
            continue;
        }
        return .{ .offset = pos, .hdr = hdr };
    }
    return null;
}

/// Parse MP3 stream metadata (ID3v2/v1, verified frame sync, Xing/Info/LAME/VBRI).
pub fn parseMp3Header(bytes: []const u8) Mp3Error!Mp3Info {
    if (bytes.len < 4) return Mp3Error.TooShort;
    const id3v2_size = try skipId3v2(bytes);

    var audio_end = bytes.len;
    var has_id3v1 = false;
    if (audio_end >= id3v2_size + 128 and
        std.mem.eql(u8, bytes[audio_end - 128 .. audio_end - 125], "TAG"))
    {
        has_id3v1 = true;
        audio_end -= 128;
    }

    const found = findSync(bytes, id3v2_size, audio_end) orelse return Mp3Error.NoSync;
    var audio_offset = found.offset;
    var vbr: VbrInfo = .{};
    if (found.offset + found.hdr.frame_bytes <= audio_end) {
        if (parseVbrHeader(bytes[found.offset..audio_end], found.hdr)) |v| {
            vbr = v;
            audio_offset = found.offset + found.hdr.frame_bytes;
        }
    }

    return .{
        .first_frame = found.hdr,
        .vbr = vbr,
        .id3v2_size = id3v2_size,
        .has_id3v1 = has_id3v1,
        .audio_offset = audio_offset,
        .audio_end = audio_end,
    };
}

const SideInfo = struct {
    main_data_begin: u16 = 0,
    scfsi: [2][4]bool = @splat(@splat(false)),
    gr: [2][2]synth.GranuleInfo = @splat(@splat(.{})),
};

fn parseSideInfo(hdr: FrameHeader, side_bytes: []const u8) Mp3Error!SideInfo {
    var br = synth.BitReader.init(side_bytes);
    var si: SideInfo = .{};
    const ch_count = hdr.channels();
    const gr_count = hdr.granules();
    const is_mpeg1 = hdr.version.isMpeg1();
    const sfb_sr_idx = hdr.sfbSrIndex();
    const is_8khz = hdr.sample_rate_hz == 8_000;

    if (is_mpeg1) {
        si.main_data_begin = @intCast(try br.readBitsChecked(9));
        _ = try br.readBitsChecked(if (ch_count == 1) 5 else 3);
        for (0..ch_count) |ch| {
            for (0..4) |band| {
                si.scfsi[ch][band] = (try br.readBitsChecked(1)) != 0;
            }
        }
    } else {
        si.main_data_begin = @intCast(try br.readBitsChecked(8));
        _ = try br.readBitsChecked(if (ch_count == 1) 1 else 2);
    }

    for (0..gr_count) |g| {
        for (0..ch_count) |ch| {
            var gr = &si.gr[g][ch];
            gr.sfb_sr_idx = sfb_sr_idx;
            gr.is_mpeg1 = is_mpeg1;
            gr.is_8khz = is_8khz;
            gr.part2_3_length = @intCast(try br.readBitsChecked(12));
            gr.big_values = @intCast(try br.readBitsChecked(9));
            if (gr.big_values > 288) return Mp3Error.InvalidSideInfo;
            gr.global_gain = @intCast(try br.readBitsChecked(8));
            gr.scalefac_compress = @intCast(try br.readBitsChecked(if (is_mpeg1) 4 else 9));
            gr.window_switching = (try br.readBitsChecked(1)) != 0;

            if (gr.window_switching) {
                gr.block_type = @intCast(try br.readBitsChecked(2));
                if (gr.block_type == 0) return Mp3Error.InvalidSideInfo;
                gr.mixed_block = (try br.readBitsChecked(1)) != 0;
                gr.table_select[0] = @intCast(try br.readBitsChecked(5));
                gr.table_select[1] = @intCast(try br.readBitsChecked(5));
                gr.table_select[2] = 0;
                for (0..3) |w| gr.subblock_gain[w] = @intCast(try br.readBitsChecked(3));
                gr.region0_count = if (gr.block_type == 2 and !gr.mixed_block) 8 else 7;
                gr.region1_count = 36;
            } else {
                gr.block_type = 0;
                gr.mixed_block = false;
                for (0..3) |r| gr.table_select[r] = @intCast(try br.readBitsChecked(5));
                gr.region0_count = @intCast(try br.readBitsChecked(4));
                gr.region1_count = @intCast(try br.readBitsChecked(3));
            }
            if (is_mpeg1) {
                gr.preflag = (try br.readBitsChecked(1)) != 0;
            }
            gr.scalefac_scale = @intCast(try br.readBitsChecked(1));
            gr.count1_table = @intCast(try br.readBitsChecked(1));
        }
    }
    return si;
}

fn floatToI32(v: f32) i32 {
    if (!std.math.isFinite(v)) return 0;
    const d: f64 = std.math.clamp(@as(f64, v), -1.0, 1.0);
    if (d >= 1.0) return std.math.maxInt(i32);
    if (d <= -1.0) return std.math.minInt(i32);
    const scaled = std.math.clamp(d * 2147483648.0, -2147483648.0, 2147483647.0);
    return @intFromFloat(scaled);
}

fn floatToI16(v: f32) i16 {
    if (!std.math.isFinite(v)) return 0;
    const scaled = std.math.clamp(@as(f64, v) * 32768.0, -32768.0, 32767.0);
    return @intFromFloat(@round(scaled));
}

pub const DecodeOptions = struct {
    /// Resync past corrupt frames instead of aborting on the first bad frame.
    conceal_errors: bool = false,
};

/// Zero-heap caller-owned streaming MP3 decoder (38640 B struct, 0 bytes static `.bss`).
pub const Decoder = struct {
    info: Mp3Info = undefined,
    file: []const u8 = &.{},
    options: DecodeOptions = .{},
    pos: usize = 0,
    finished: bool = false,
    frames_decoded: u32 = 0,
    corrupt_frames: u32 = 0,

    // Bounded bit reservoir and synthesis history.
    reservoir: [reservoir_buf_size]u8 = @splat(0),
    reservoir_len: usize = 0,
    overlap: [2][32][18]f32 = @splat(@splat(@splat(0.0))),
    synth_state: [2]synth.SynthState = @splat(.{}),

    // Per-granule decode scratch (kept in Decoder so stack usage stays < 1 KiB).
    is_vals: [576]i32 = @splat(0),
    xr: [2][576]f32 = @splat(@splat(0.0)),
    reorder_tmp: [576]f32 = @splat(0.0),
    pcm_f32: [2][576]f32 = @splat(@splat(0.0)),

    // Decoded PCM staging buffer for one MP3 frame (up to 1152 stereo frames).
    pcm_out: [max_samples_per_frame][2]f32 = @splat(@splat(0.0)),
    pcm_len: u16 = 0,
    pcm_pos: u16 = 0,

    pub fn initInPlace(self: *Decoder, info: Mp3Info, file_bytes: []const u8, options: DecodeOptions) void {
        self.info = info;
        self.file = file_bytes;
        self.options = options;
        self.rewind();
    }

    pub fn rewind(self: *Decoder) void {
        self.pos = self.info.audio_offset;
        self.finished = false;
        self.frames_decoded = 0;
        self.corrupt_frames = 0;
        self.reservoir_len = 0;
        self.overlap = @splat(@splat(@splat(0.0)));
        self.synth_state = @splat(.{});
        self.pcm_len = 0;
        self.pcm_pos = 0;
    }

    pub fn isFinished(self: *const Decoder) bool {
        return self.finished and self.pcm_pos >= self.pcm_len;
    }

    /// Seek to `target_ms`, clearing synthesis/reservoir state and resyncing to a valid frame.
    pub fn seekMs(self: *Decoder, target_ms: u32) Mp3Error!void {
        const approx = self.info.seekByteOffset(target_ms);
        const found = findSync(self.file, approx, self.info.audio_end) orelse
            findSync(self.file, self.info.audio_offset, self.info.audio_end) orelse
            return Mp3Error.NoSync;
        self.pos = found.offset;
        self.finished = false;
        self.reservoir_len = 0;
        self.overlap = @splat(@splat(@splat(0.0)));
        self.synth_state = @splat(.{});
        self.pcm_len = 0;
        self.pcm_pos = 0;
    }

    /// Decode the next MP3 frame into `self.pcm_out`. Returns `false` at EOF.
    pub fn decodeNextFrame(self: *Decoder) Mp3Error!bool {
        while (self.pos + 4 <= self.info.audio_end) {
            const hdr = parseFrameHeader(self.file[self.pos..self.info.audio_end]) catch |err| {
                if (!self.options.conceal_errors) return err;
                self.corrupt_frames += 1;
                const next = findSync(self.file, self.pos + 1, self.info.audio_end) orelse {
                    self.finished = true;
                    return false;
                };
                self.pos = next.offset;
                self.reservoir_len = 0;
                continue;
            };

            if (self.pos + hdr.frame_bytes > self.info.audio_end) {
                self.finished = true;
                return false;
            }

            const frame = self.file[self.pos .. self.pos + hdr.frame_bytes];
            self.pos += hdr.frame_bytes;

            const side_off = hdr.headerAndCrcBytes();
            const main_off = hdr.mainDataOffset();
            var si = parseSideInfo(hdr, frame[side_off..main_off]) catch |err| {
                if (!self.options.conceal_errors) return err;
                self.corrupt_frames += 1;
                self.reservoir_len = 0;
                continue;
            };

            const main_data = frame[main_off..];
            if (si.main_data_begin > self.reservoir_len) {
                // Reservoir not warm yet (e.g. immediately after seek): append and continue.
                self.appendReservoir(main_data);
                continue;
            }

            // Build contiguous granule main-data view inside `self.reservoir`.
            const keep_start = self.reservoir_len - si.main_data_begin;
            const total_main = si.main_data_begin + main_data.len;
            if (total_main > reservoir_buf_size) return Mp3Error.CorruptFrame;

            if (keep_start > 0 and si.main_data_begin > 0) {
                std.mem.copyForwards(u8, self.reservoir[0..si.main_data_begin], self.reservoir[keep_start..self.reservoir_len]);
            }
            @memcpy(self.reservoir[si.main_data_begin..total_main], main_data);

            var br = synth.BitReader.init(self.reservoir[0..total_main]);
            const ch_count = hdr.channels();
            const gr_count = hdr.granules();
            var sf: [2]synth.Scalefactors = @splat(.{});
            var prev_sf: [2]synth.Scalefactors = @splat(.{});

            for (0..gr_count) |g| {
                for (0..ch_count) |ch| {
                    const gr = &si.gr[g][ch];
                    const part2_3_start = br.pos;
                    const part2_3_end = @min(part2_3_start + gr.part2_3_length, br.limit_bits);

                    if (hdr.version.isMpeg1()) {
                        synth.readScalefactorsMpeg1(&br, gr, &si.scfsi[ch], g, &prev_sf[ch], &sf[ch]);
                        if (g == 0) prev_sf[ch] = sf[ch];
                    } else {
                        const is_int_ch1 = ch == 1 and hdr.intensityStereo();
                        synth.readScalefactorsMpeg2(&br, gr, is_int_ch1, &sf[ch]);
                    }

                    if (br.pos > part2_3_end) br.pos = part2_3_end;
                    synth.decodeHuffman(&br, gr, part2_3_end, &self.is_vals);
                    synth.requantize(gr, &sf[ch], &self.is_vals, &self.xr[ch]);
                }

                if (ch_count == 2 and hdr.channel_mode == .joint_stereo) {
                    synth.stereoProcess(
                        &si.gr[g][0],
                        &si.gr[g][1],
                        &sf[1],
                        hdr.msStereo(),
                        hdr.intensityStereo(),
                        &self.xr[0],
                        &self.xr[1],
                    );
                }

                for (0..ch_count) |ch| {
                    const gr = &si.gr[g][ch];
                    synth.reorder(gr, &self.xr[ch], &self.reorder_tmp);
                    synth.antialias(gr, &self.xr[ch]);
                    synth.hybridImdct(gr, &self.xr[ch], &self.overlap[ch]);
                    synth.synthPolyphase(&self.synth_state[ch], &self.xr[ch], &self.pcm_f32[ch]);
                }

                const out_base = g * 576;
                for (0..576) |i| {
                    const l = self.pcm_f32[0][i];
                    const r = if (ch_count == 2) self.pcm_f32[1][i] else l;
                    self.pcm_out[out_base + i] = .{ l, r };
                }
            }

            // Retain trailing bytes for the next frame's bit reservoir.
            const retain = @min(total_main, max_reservoir_back);
            if (retain > 0 and total_main > retain) {
                std.mem.copyForwards(u8, self.reservoir[0..retain], self.reservoir[total_main - retain .. total_main]);
            }
            self.reservoir_len = retain;

            self.pcm_len = hdr.samples_per_frame;
            self.pcm_pos = 0;
            self.frames_decoded += 1;
            return true;
        }
        self.finished = true;
        return false;
    }

    fn appendReservoir(self: *Decoder, main_data: []const u8) void {
        if (main_data.len >= max_reservoir_back) {
            @memcpy(self.reservoir[0..max_reservoir_back], main_data[main_data.len - max_reservoir_back ..]);
            self.reservoir_len = max_reservoir_back;
            return;
        }
        const total = self.reservoir_len + main_data.len;
        if (total > max_reservoir_back) {
            const drop = total - max_reservoir_back;
            const keep = self.reservoir_len - drop;
            if (keep > 0) {
                std.mem.copyForwards(u8, self.reservoir[0..keep], self.reservoir[drop..self.reservoir_len]);
            }
            @memcpy(self.reservoir[keep .. keep + main_data.len], main_data);
            self.reservoir_len = max_reservoir_back;
        } else {
            @memcpy(self.reservoir[self.reservoir_len..total], main_data);
            self.reservoir_len = total;
        }
    }

    /// Stream up to `out.len` left-justified 32-bit stereo PCM frames (mono duplicated).
    pub fn readPcmFramesI32(self: *Decoder, out: []PcmFrameI32) Mp3Error!usize {
        var n: usize = 0;
        while (n < out.len) {
            if (self.pcm_pos >= self.pcm_len) {
                const more = self.decodeNextFrame() catch |err| {
                    if (n > 0) break;
                    return err;
                };
                if (!more) break;
                continue;
            }
            const take: usize = @min(@as(usize, self.pcm_len - self.pcm_pos), out.len - n);
            for (0..take) |i| {
                const s = self.pcm_out[self.pcm_pos + i];
                out[n + i] = .{ .left = floatToI32(s[0]), .right = floatToI32(s[1]) };
            }
            self.pcm_pos += @intCast(take);
            n += take;
        }
        return n;
    }

    /// Stream up to `out.len` 16-bit stereo PCM frames (mono duplicated).
    pub fn readPcmFramesI16(self: *Decoder, out: []PcmFrameI16) Mp3Error!usize {
        var n: usize = 0;
        while (n < out.len) {
            if (self.pcm_pos >= self.pcm_len) {
                const more = self.decodeNextFrame() catch |err| {
                    if (n > 0) break;
                    return err;
                };
                if (!more) break;
                continue;
            }
            const take: usize = @min(@as(usize, self.pcm_len - self.pcm_pos), out.len - n);
            for (0..take) |i| {
                const s = self.pcm_out[self.pcm_pos + i];
                out[n + i] = .{ .left = floatToI16(s[0]), .right = floatToI16(s[1]) };
            }
            self.pcm_pos += @intCast(take);
            n += take;
        }
        return n;
    }

    /// Emit interleaved L/R left-justified `u32` words (even count) ready for
    /// `PcmStagingRing.writePcmWords`.
    pub fn readPcmWords(self: *Decoder, out: []u32) Mp3Error!usize {
        const max_frames = out.len / 2;
        var n: usize = 0;
        while (n < max_frames) {
            if (self.pcm_pos >= self.pcm_len) {
                const more = self.decodeNextFrame() catch |err| {
                    if (n > 0) break;
                    return err;
                };
                if (!more) break;
                continue;
            }
            const take: usize = @min(@as(usize, self.pcm_len - self.pcm_pos), max_frames - n);
            for (0..take) |i| {
                const s = self.pcm_out[self.pcm_pos + i];
                out[(n + i) * 2] = @bitCast(floatToI32(s[0]));
                out[(n + i) * 2 + 1] = @bitCast(floatToI32(s[1]));
            }
            self.pcm_pos += @intCast(take);
            n += take;
        }
        return n * 2;
    }
};

test "skipId3v2 decodes synchsafe sizes, footer flag, and rejects invalid synchsafe bytes" {
    var buf: [64]u8 = @splat(0);
    // ID3v2.3 tag with synchsafe size = 16 -> total 26 bytes.
    @memcpy(buf[0..3], "ID3");
    buf[3] = 3;
    buf[4] = 0;
    buf[5] = 0;
    buf[6] = 0;
    buf[7] = 0;
    buf[8] = 0;
    buf[9] = 16;
    try std.testing.expectEqual(@as(usize, 26), try skipId3v2(&buf));

    // ID3v2.4 with footer flag (0x10) adds 10 bytes -> 36 bytes.
    buf[3] = 4;
    buf[5] = 0x10;
    try std.testing.expectEqual(@as(usize, 36), try skipId3v2(&buf));

    // Invalid non-synchsafe byte (>= 0x80) rejected.
    buf[9] = 0x80;
    try std.testing.expectError(Mp3Error.InvalidHeader, skipId3v2(&buf));
}

test "parseFrameHeader validates MPEG-1/2/2.5 Layer III headers and rejects invalid frames" {
    // MPEG-1 Layer III, no CRC, 128 kbps (idx 9), 44.1 kHz (idx 0), no pad, joint stereo (MS).
    const m1 = [_]u8{ 0xFF, 0xFB, 0x90, 0x64 };
    const h1 = try parseFrameHeader(&m1);
    try std.testing.expectEqual(MpegVersion.mpeg1, h1.version);
    try std.testing.expectEqual(@as(u16, 128), h1.bitrate_kbps);
    try std.testing.expectEqual(@as(u32, 44_100), h1.sample_rate_hz);
    try std.testing.expectEqual(@as(u16, 417), h1.frame_bytes);
    try std.testing.expectEqual(@as(u16, 1152), h1.samples_per_frame);
    try std.testing.expectEqual(ChannelMode.joint_stereo, h1.channel_mode);
    try std.testing.expect(h1.msStereo());
    try std.testing.expect(!h1.intensityStereo());

    // MPEG-2 Layer III, CRC present, 64 kbps (idx 8), 22.05 kHz (idx 0), mono.
    const m2 = [_]u8{ 0xFF, 0xF2, 0x80, 0xC0 };
    const h2 = try parseFrameHeader(&m2);
    try std.testing.expectEqual(MpegVersion.mpeg2, h2.version);
    try std.testing.expect(h2.has_crc);
    try std.testing.expectEqual(@as(u16, 64), h2.bitrate_kbps);
    try std.testing.expectEqual(@as(u32, 22_050), h2.sample_rate_hz);
    try std.testing.expectEqual(@as(u8, 1), h2.channels());
    try std.testing.expectEqual(@as(u16, 576), h2.samples_per_frame);

    // MPEG-2.5 Layer III, no CRC, 32 kbps (idx 4), 11.025 kHz (idx 0), stereo.
    const m25 = [_]u8{ 0xFF, 0xE3, 0x40, 0x00 };
    const h25 = try parseFrameHeader(&m25);
    try std.testing.expectEqual(MpegVersion.mpeg2_5, h25.version);
    try std.testing.expectEqual(@as(u32, 11_025), h25.sample_rate_hz);

    // Reject Layer II, free bitrate, reserved version, and bad sync.
    try std.testing.expectError(Mp3Error.UnsupportedLayer, parseFrameHeader(&[_]u8{ 0xFF, 0xFD, 0x90, 0x00 }));
    try std.testing.expectError(Mp3Error.UnsupportedFreeBitrate, parseFrameHeader(&[_]u8{ 0xFF, 0xFB, 0x00, 0x00 }));
    try std.testing.expectError(Mp3Error.InvalidHeader, parseFrameHeader(&[_]u8{ 0xFF, 0xEB, 0x90, 0x00 }));
    try std.testing.expectError(Mp3Error.NoSync, parseFrameHeader(&[_]u8{ 0x00, 0xFB, 0x90, 0x00 }));
}

test "parseVbrHeader decodes Xing/LAME and VBRI headers with seek TOC" {
    // Build a synthetic 417-byte MPEG-1 128 kbps 44.1 kHz stereo Xing+LAME frame.
    var xing_frame: [417]u8 = @splat(0);
    xing_frame[0] = 0xFF;
    xing_frame[1] = 0xFB;
    xing_frame[2] = 0x90;
    xing_frame[3] = 0x00;
    const xoff: usize = 36;
    @memcpy(xing_frame[xoff..][0..4], "Xing");
    std.mem.writeInt(u32, xing_frame[xoff + 4 ..][0..4], 0x0F, .big);
    std.mem.writeInt(u32, xing_frame[xoff + 8 ..][0..4], 1000, .big); // frames
    std.mem.writeInt(u32, xing_frame[xoff + 12 ..][0..4], 417_000, .big); // bytes
    for (0..100) |i| xing_frame[xoff + 16 + i] = @intCast((i * 256) / 100);
    std.mem.writeInt(u32, xing_frame[xoff + 116 ..][0..4], 90, .big);
    const lame_off = xoff + 120;
    @memcpy(xing_frame[lame_off..][0..9], "LAME3.100");
    // delay = 576 (0x240), padding = 1152 (0x480) -> bytes: 0x24, 0x04, 0x80
    xing_frame[lame_off + 21] = 0x24;
    xing_frame[lame_off + 22] = 0x04;
    xing_frame[lame_off + 23] = 0x80;

    const hdr = try parseFrameHeader(&xing_frame);
    const vbr = parseVbrHeader(&xing_frame, hdr).?;
    try std.testing.expectEqual(VbrTagType.xing, vbr.tag_type);
    try std.testing.expectEqual(@as(u32, 1000), vbr.total_frames);
    try std.testing.expectEqual(@as(u32, 417_000), vbr.total_bytes);
    try std.testing.expect(vbr.has_toc);
    try std.testing.expect(vbr.has_lame);
    try std.testing.expectEqual(@as(u16, 576), vbr.encoder_delay);
    try std.testing.expectEqual(@as(u16, 1152), vbr.encoder_padding);

    // Build a synthetic VBRI frame.
    var vbri_frame: [417]u8 = @splat(0);
    @memcpy(vbri_frame[0..4], xing_frame[0..4]);
    @memcpy(vbri_frame[36..40], "VBRI");
    std.mem.writeInt(u16, vbri_frame[40..42], 1, .big);
    std.mem.writeInt(u16, vbri_frame[44..46], 75, .big);
    std.mem.writeInt(u32, vbri_frame[46..50], 200_000, .big);
    std.mem.writeInt(u32, vbri_frame[50..54], 500, .big);
    std.mem.writeInt(u16, vbri_frame[54..56], 4, .big); // 4 entries
    std.mem.writeInt(u16, vbri_frame[56..58], 1, .big); // scale 1
    std.mem.writeInt(u16, vbri_frame[58..60], 2, .big); // 2 bytes/entry
    std.mem.writeInt(u16, vbri_frame[60..62], 125, .big);
    for (0..4) |e| std.mem.writeInt(u16, vbri_frame[62 + e * 2 ..][0..2], 50_000, .big);

    const vbri = parseVbrHeader(&vbri_frame, hdr).?;
    try std.testing.expectEqual(VbrTagType.vbri, vbri.tag_type);
    try std.testing.expectEqual(@as(u32, 500), vbri.total_frames);
    try std.testing.expectEqual(@as(u32, 200_000), vbri.total_bytes);
    try std.testing.expect(vbri.has_toc);
    try std.testing.expect(vbri.toc[50] >= 120 and vbri.toc[50] <= 136);
}

// Real ffmpeg libmp3lame-encoded 1 kHz mono 44.1 kHz MP3 fixture (ID3v2 + Info/LAME + 10 frames).
const fixture_1khz_mp3 = [1794]u8{
    0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x23, 0x54, 0x53, 0x53, 0x45, 0x00, 0x00,
    0x00, 0x0f, 0x00, 0x00, 0x03, 0x4c, 0x61, 0x76, 0x66, 0x35, 0x39, 0x2e, 0x32, 0x37, 0x2e, 0x31,
    0x30, 0x30, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xfb, 0x40,
    0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x49, 0x6e, 0x66, 0x6f, 0x00, 0x00, 0x00, 0x0f, 0x00, 0x00, 0x00, 0x0a, 0x00, 0x00,
    0x06, 0xd5, 0x00, 0x31, 0x31, 0x31, 0x31, 0x31, 0x31, 0x31, 0x31, 0x31, 0x48, 0x48, 0x48, 0x48,
    0x48, 0x48, 0x48, 0x48, 0x48, 0x48, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f, 0x5f,
    0x76, 0x76, 0x76, 0x76, 0x76, 0x76, 0x76, 0x76, 0x76, 0x76, 0x8d, 0x8d, 0x8d, 0x8d, 0x8d, 0x8d,
    0x8d, 0x8d, 0x8d, 0x8d, 0xa4, 0xa4, 0xa4, 0xa4, 0xa4, 0xa4, 0xa4, 0xa4, 0xa4, 0xa4, 0xbb, 0xbb,
    0xbb, 0xbb, 0xbb, 0xbb, 0xbb, 0xbb, 0xbb, 0xbb, 0xd2, 0xd2, 0xd2, 0xd2, 0xd2, 0xd2, 0xd2, 0xd2,
    0xd2, 0xd2, 0xe9, 0xe9, 0xe9, 0xe9, 0xe9, 0xe9, 0xe9, 0xe9, 0xe9, 0xe9, 0xff, 0xff, 0xff, 0xff,
    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00, 0x4c, 0x61, 0x76, 0x63, 0x35, 0x39,
    0x2e, 0x33, 0x37, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x24,
    0x04, 0xda, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x06, 0xd5, 0xf8, 0xf1, 0xe1, 0x54, 0x00, 0x00,
    0x00, 0x00, 0x00, 0xff, 0xfb, 0x30, 0xc4, 0x00, 0x00, 0x07, 0x38, 0x35, 0x40, 0x74, 0xf3, 0x00,
    0x01, 0x14, 0x90, 0x67, 0xc3, 0x38, 0xd0, 0x00, 0x01, 0xd9, 0x24, 0x00, 0xd3, 0x34, 0xcd, 0x33,
    0x4c, 0xd3, 0x3a, 0xd9, 0xdf, 0xa7, 0xcd, 0x07, 0x11, 0xf6, 0x02, 0x58, 0x00, 0x70, 0x00, 0x60,
    0x0a, 0xc1, 0xbe, 0x58, 0xc6, 0x41, 0x00, 0x00, 0x00, 0x81, 0x04, 0x01, 0x30, 0x7c, 0x1f, 0x07,
    0xdf, 0x28, 0x73, 0x58, 0x3e, 0x7f, 0x28, 0x18, 0x94, 0xf7, 0xf4, 0x79, 0xfe, 0x8f, 0x7f, 0x47,
    0xbf, 0xa1, 0x09, 0xc0, 0x10, 0x17, 0xff, 0xf9, 0x83, 0xc3, 0x86, 0x0e, 0x12, 0xe8, 0x2e, 0x40,
    0xf0, 0xa8, 0x8c, 0xe0, 0x4a, 0x03, 0x08, 0x86, 0x8c, 0x0e, 0xc5, 0x56, 0x43, 0x83, 0xa1, 0x01,
    0xc1, 0x70, 0x32, 0x40, 0x74, 0xf8, 0x1e, 0xa2, 0x7c, 0x23, 0x5f, 0x88, 0xd1, 0x22, 0x3d, 0x47,
    0x0f, 0xf9, 0x91, 0x78, 0x92, 0x31, 0x2e, 0xff, 0xe5, 0xd4, 0x92, 0x2f, 0x22, 0x77, 0xe5, 0x44,
    0x41, 0x50, 0x57, 0xf8, 0x88, 0xf0, 0x2a, 0xff, 0xfd, 0xc4, 0x01, 0x40, 0x52, 0x60, 0x30, 0xff,
    0xfb, 0x32, 0xc4, 0x04, 0x01, 0x46, 0xe8, 0x2d, 0x14, 0x1d, 0xec, 0x00, 0x01, 0x09, 0x85, 0xa1,
    0xe1, 0xbf, 0xe9, 0x40, 0x08, 0xa6, 0x0a, 0x80, 0x8e, 0x60, 0x74, 0x02, 0x66, 0x05, 0x00, 0xde,
    0x61, 0x8c, 0x2f, 0x26, 0x44, 0x84, 0x66, 0x64, 0x59, 0xd5, 0xa7, 0x14, 0x08, 0xf0, 0x62, 0xb6,
    0x10, 0x66, 0x12, 0x40, 0x76, 0x60, 0x74, 0x0a, 0x66, 0x04, 0x80, 0x10, 0x04, 0x50, 0x2c, 0xca,
    0x9a, 0x37, 0xfa, 0x3c, 0x01, 0xbf, 0xac, 0x32, 0x56, 0x40, 0x52, 0x09, 0x67, 0x8c, 0x08, 0x2c,
    0xc3, 0xc3, 0x8c, 0x94, 0xa8, 0xcf, 0x15, 0x4e, 0x2f, 0x90, 0xc2, 0x26, 0x48, 0xac, 0xd7, 0x04,
    0x0a, 0xe0, 0xc1, 0x1a, 0x02, 0x34, 0xec, 0xb0, 0x33, 0x81, 0xd3, 0x39, 0x98, 0xaa, 0x66, 0x5b,
    0x2e, 0x18, 0xcb, 0x53, 0x11, 0xc8, 0xa9, 0x9e, 0x62, 0x91, 0x7d, 0x1a, 0xef, 0xd3, 0x6b, 0xff,
    0x57, 0xdd, 0xdc, 0xbf, 0xd1, 0x45, 0xff, 0xff, 0x2a, 0x00, 0x18, 0x70, 0x18, 0x84, 0x20, 0x08,
    0x2a, 0x61, 0xa2, 0x86, 0x5a, 0x48, 0x6a, 0x87, 0xa7, 0x87, 0x38, 0x61, 0xff, 0xfb, 0x32, 0xc4,
    0x0b, 0x03, 0xc8, 0xa8, 0x49, 0x0c, 0x0d, 0xfc, 0x4a, 0x81, 0x0c, 0x09, 0x21, 0x81, 0x9f, 0xed,
    0x08, 0x7d, 0x19, 0x7a, 0x6f, 0xc5, 0x03, 0xc0, 0x60, 0xc6, 0x00, 0xb2, 0x60, 0x42, 0x80, 0x24,
    0x24, 0x03, 0x88, 0x40, 0x04, 0x65, 0xf7, 0x4d, 0xe6, 0x93, 0x2a, 0xae, 0xff, 0x4a, 0x8a, 0x6a,
    0x69, 0x57, 0xd0, 0xb7, 0x7e, 0x33, 0x4a, 0xda, 0xfe, 0x9d, 0x5f, 0x7d, 0xf7, 0x0a, 0xfe, 0xca,
    0x3f, 0xff, 0x45, 0x80, 0x89, 0x45, 0x2c, 0x14, 0x38, 0x98, 0x14, 0xc3, 0x8c, 0xc0, 0x10, 0x14,
    0xa4, 0x40, 0xcb, 0x18, 0x64, 0x80, 0x9c, 0x1c, 0x26, 0xc0, 0x0b, 0x86, 0x06, 0x90, 0x0f, 0x23,
    0x01, 0x40, 0x18, 0xd8, 0x48, 0x14, 0x15, 0x10, 0x19, 0xfc, 0xc7, 0x75, 0xbf, 0xff, 0xd7, 0xf7,
    0xf7, 0xfb, 0xb0, 0xc2, 0x6b, 0x4f, 0xbe, 0xb9, 0x96, 0xa7, 0x55, 0xf5, 0xa7, 0xf4, 0x77, 0x7f,
    0xa1, 0x7f, 0x52, 0x55, 0xff, 0xfd, 0x15, 0x40, 0x0c, 0x44, 0x0c, 0x40, 0x0c, 0x17, 0x0d, 0x2c,
    0x00, 0x15, 0x88, 0x9a, 0x20, 0xf1, 0xdc, 0xcd, 0x98, 0xff, 0xfb, 0x32, 0xc4, 0x0a, 0x83, 0xc8,
    0x80, 0x2d, 0x0c, 0x0d, 0xff, 0x6a, 0x01, 0x16, 0x09, 0x21, 0x81, 0xcf, 0xd1, 0x40, 0x5e, 0x06,
    0xcc, 0x1b, 0xe6, 0x81, 0x01, 0x98, 0x31, 0x00, 0x33, 0x1c, 0x39, 0x49, 0x9f, 0x0b, 0x18, 0xf8,
    0x99, 0x81, 0x84, 0x97, 0x01, 0x73, 0xc6, 0x16, 0xdc, 0xdc, 0x42, 0x7d, 0x14, 0x8d, 0xfa, 0xa6,
    0x28, 0xd5, 0x1a, 0xd7, 0xa7, 0x77, 0x5a, 0xeb, 0xfb, 0xae, 0x9b, 0xbb, 0xe9, 0xff, 0xde, 0x93,
    0xb8, 0x0c, 0x57, 0x02, 0x00, 0x0c, 0x06, 0x01, 0x44, 0x40, 0xb8, 0x34, 0xc5, 0x05, 0x03, 0x46,
    0xc1, 0xcc, 0x26, 0x05, 0x51, 0x8d, 0x98, 0xe0, 0xcc, 0xcc, 0x13, 0xc0, 0x2b, 0x00, 0xf5, 0xc9,
    0x03, 0x64, 0x90, 0x0c, 0xd9, 0x70, 0x30, 0xe1, 0xc0, 0x38, 0x00, 0x6a, 0xb2, 0x21, 0x57, 0xae,
    0xf5, 0x67, 0xdc, 0x8d, 0xfd, 0xd5, 0xcc, 0xfe, 0xf6, 0xd3, 0xfa, 0x57, 0x5f, 0xdf, 0x5d, 0xf7,
    0x6a, 0xda, 0xe5, 0xff, 0xfd, 0x37, 0x61, 0x23, 0x19, 0x7a, 0x05, 0x81, 0xe2, 0x40, 0xd0, 0x40,
    0x74, 0x08, 0x5e, 0x31, 0xec, 0x7c, 0xff, 0xfb, 0x30, 0xc4, 0x09, 0x83, 0xc7, 0x98, 0x2d, 0x0e,
    0x0e, 0x7f, 0x4a, 0x01, 0x03, 0x89, 0x61, 0x81, 0xcf, 0xd1, 0x40, 0xc1, 0x46, 0x5b, 0x10, 0xce,
    0x4a, 0x0d, 0xbc, 0xc0, 0xa4, 0x02, 0xe8, 0xd9, 0xcd, 0x32, 0xc8, 0x8c, 0x69, 0x10, 0x30, 0x32,
    0xfc, 0x2f, 0x79, 0x00, 0xd6, 0x6f, 0x68, 0x9a, 0xcf, 0xf5, 0x74, 0xeb, 0xa9, 0xb4, 0xef, 0xe8,
    0x5d, 0x7f, 0xfd, 0xdf, 0xbf, 0xff, 0xbf, 0x68, 0xac, 0x82, 0x4c, 0x09, 0x0e, 0x0f, 0x18, 0x50,
    0x0a, 0x61, 0x61, 0xa9, 0x81, 0xcf, 0xc0, 0xcb, 0x18, 0x21, 0xb9, 0x63, 0x05, 0x18, 0x42, 0xf0,
    0xa0, 0x1c, 0xc0, 0x2f, 0x84, 0x02, 0x15, 0x01, 0x83, 0x1e, 0x02, 0x80, 0xc1, 0x60, 0x81, 0xe3,
    0x21, 0x2a, 0xf5, 0x5d, 0xf9, 0xed, 0xf7, 0x37, 0x4e, 0xd6, 0x7d, 0xb1, 0x5d, 0xed, 0x77, 0xdb,
    0x4f, 0xa3, 0x6a, 0x2c, 0xfc, 0xc2, 0xff, 0xff, 0x6e, 0xe2, 0x71, 0x06, 0x02, 0x02, 0x48, 0xd2,
    0x2c, 0xde, 0xbc, 0xc0, 0x25, 0x01, 0xa8, 0xc0, 0x4c, 0x04, 0x94, 0xc1, 0x3d, 0x5b, 0xe0, 0xcd,
    0x8b, 0x0d, 0xff, 0xfb, 0x32, 0xc4, 0x0e, 0x03, 0xc7, 0x8c, 0x2d, 0x0e, 0x0c, 0xff, 0x48, 0x40,
    0xe4, 0x09, 0x22, 0x01, 0xbf, 0xd1, 0x40, 0xdc, 0xc0, 0x9b, 0x02, 0xe8, 0xd2, 0x49, 0x02, 0x9a,
    0x43, 0xf5, 0xbe, 0x99, 0xab, 0xfa, 0x42, 0x3f, 0x6e, 0x21, 0xa5, 0x68, 0xfd, 0x4a, 0x4f, 0xeb,
    0xab, 0x47, 0xa7, 0xff, 0x75, 0xca, 0xfd, 0x1f, 0xff, 0xec, 0x6c, 0x20, 0xd8, 0xbb, 0xa6, 0x02,
    0x08, 0x61, 0x41, 0x66, 0x38, 0x46, 0x66, 0x29, 0x46, 0xdd, 0xa2, 0x60, 0xe4, 0xa1, 0x74, 0x69,
    0x9f, 0x84, 0xfe, 0x60, 0x73, 0x80, 0xfc, 0x07, 0x11, 0x58, 0x19, 0x30, 0xc1, 0xd2, 0x8c, 0x70,
    0x7c, 0xa2, 0xca, 0x27, 0x6a, 0x5f, 0xf5, 0xe7, 0xfa, 0x3f, 0x5d, 0xf4, 0xea, 0xfe, 0xee, 0x8d,
    0x55, 0xff, 0xfd, 0xa5, 0x38, 0x08, 0x68, 0x40, 0x06, 0x09, 0x0e, 0x30, 0x80, 0xf3, 0x22, 0x21,
    0x34, 0x73, 0x83, 0xa4, 0x99, 0x30, 0xa3, 0x4c, 0x88, 0x36, 0xc8, 0x41, 0xd9, 0x30, 0x54, 0xc0,
    0x56, 0x3d, 0xc5, 0x43, 0xad, 0x07, 0x10, 0x4b, 0x45, 0x81, 0x69, 0x52, 0x95, 0xec, 0xc5, 0xff,
    0xfb, 0x32, 0xc4, 0x17, 0x03, 0xc7, 0x44, 0x2d, 0x0e, 0x0d, 0xff, 0x4a, 0x00, 0xdd, 0x89, 0x22,
    0x01, 0xbf, 0xd1, 0x40, 0xa8, 0xff, 0x55, 0xfe, 0xaa, 0xb6, 0xff, 0xd5, 0xf7, 0x77, 0xdf, 0xf4,
    0xff, 0xfe, 0xd3, 0x6d, 0x25, 0x89, 0x00, 0x46, 0x42, 0x01, 0x80, 0xa6, 0x28, 0x0e, 0x67, 0x60,
    0x47, 0x2c, 0x16, 0x61, 0x32, 0x84, 0x0c, 0x6c, 0xc8, 0x80, 0x72, 0x1c, 0x13, 0xd0, 0x2b, 0x40,
    0x06, 0x2b, 0x80, 0x11, 0x80, 0xb1, 0x80, 0xf6, 0xc6, 0xa1, 0x66, 0xa5, 0x7e, 0xdc, 0xf5, 0x1f,
    0xfb, 0xff, 0xfd, 0xff, 0xff, 0xfb, 0xfe, 0x95, 0xff, 0xfd, 0xa5, 0x28, 0x08, 0x30, 0x54, 0x0c,
    0x50, 0x21, 0x0f, 0x46, 0x86, 0x4c, 0xec, 0x3c, 0xe8, 0x9b, 0x8c, 0x29, 0xf2, 0xa1, 0x4d, 0xbe,
    0x70, 0x62, 0x0c, 0x15, 0xd0, 0x12, 0x4f, 0xa1, 0xa3, 0x6a, 0x34, 0xcb, 0x0a, 0x00, 0x02, 0x41,
    0x3b, 0x28, 0x95, 0xad, 0x96, 0xda, 0x2b, 0xd3, 0xfa, 0x7f, 0x5d, 0x7b, 0x7f, 0x47, 0xff, 0xef,
    0xff, 0xfd, 0xa8, 0xe8, 0x41, 0x61, 0x7f, 0xcb, 0x80, 0xb5, 0xcb, 0x98, 0xff, 0xfb, 0x32, 0xc4,
    0x22, 0x03, 0xc7, 0x00, 0x2d, 0x0e, 0x0d, 0xff, 0x4a, 0x00, 0xdf, 0x09, 0x62, 0x01, 0xbf, 0xd1,
    0x40, 0x63, 0xa6, 0x66, 0xd9, 0x70, 0x60, 0xf3, 0x9f, 0x1e, 0x6a, 0x4c, 0x84, 0xa0, 0x60, 0x7d,
    0x80, 0xee, 0x07, 0x41, 0x70, 0x1a, 0x32, 0xa0, 0x63, 0x85, 0x03, 0x64, 0x05, 0xc1, 0x8b, 0x20,
    0x9f, 0x75, 0x7f, 0xf3, 0xfb, 0xef, 0xfd, 0xdf, 0xed, 0xaf, 0xff, 0x6f, 0xa1, 0xff, 0xff, 0x88,
    0x82, 0x80, 0xa0, 0xc0, 0x58, 0x10, 0x0c, 0x12, 0x80, 0x71, 0x44, 0x8a, 0xc0, 0x0c, 0xc1, 0xa4,
    0x55, 0x4c, 0x84, 0x48, 0x74, 0xc8, 0x8f, 0xa0, 0x4e, 0x49, 0x51, 0x90, 0xc4, 0xf0, 0x25, 0x4c,
    0x26, 0x41, 0x5c, 0xc1, 0xa4, 0x1c, 0x40, 0x40, 0xf6, 0x15, 0x6c, 0xe1, 0x25, 0x30, 0xe2, 0xdf,
    0xb4, 0x6b, 0x60, 0x4c, 0x0f, 0x07, 0xc3, 0xe1, 0xf0, 0xd4, 0x08, 0x03, 0x00, 0x00, 0x3f, 0xe4,
    0x51, 0x11, 0x73, 0x87, 0x85, 0x6f, 0x98, 0x45, 0x74, 0xe2, 0x33, 0x0c, 0xe1, 0x37, 0x0c, 0xf0,
    0x49, 0x08, 0x51, 0x9c, 0x40, 0xc8, 0x8a, 0x62, 0x78, 0xff, 0xfb, 0x30, 0xc4, 0x2e, 0x00, 0x06,
    0x78, 0x2d, 0x14, 0x15, 0xec, 0x80, 0x01, 0xbd, 0x19, 0x2c, 0xf7, 0x35, 0x40, 0x0a, 0x16, 0x00,
    0x38, 0xc0, 0xc5, 0x17, 0x04, 0x22, 0xb8, 0xcc, 0x0c, 0x81, 0xf0, 0x30, 0x87, 0x40, 0xd6, 0x23,
    0x03, 0x2e, 0x33, 0xc9, 0xc3, 0x4b, 0x03, 0x92, 0x00, 0x72, 0x50, 0xa1, 0xb0, 0x0a, 0x21, 0xf7,
    0x67, 0x37, 0x60, 0xc1, 0x00, 0xdc, 0xf0, 0x6e, 0x01, 0x14, 0x0c, 0x87, 0xfb, 0xbf, 0x8e, 0x81,
    0x67, 0x0e, 0x49, 0x3c, 0x38, 0x88, 0x8f, 0xff, 0xe5, 0x73, 0xe6, 0x85, 0xf4, 0xcc, 0x0c, 0xff,
    0xeb, 0x15, 0x05, 0x8c, 0x1a, 0x20, 0x00, 0x2c, 0x00, 0x8a, 0x20, 0xc4, 0x29, 0x68, 0xfd, 0x42,
    0x4e, 0xe0, 0x2f, 0x00, 0x2a, 0x2f, 0x23, 0xe8, 0x43, 0x8e, 0x25, 0xc9, 0xa2, 0xa9, 0x3f, 0x87,
    0xa8, 0x0c, 0xb3, 0x14, 0x28, 0x59, 0xa2, 0x20, 0x49, 0x0d, 0x4b, 0xc6, 0x34, 0x88, 0x55, 0x19,
    0x4b, 0x7c, 0x7c, 0x91, 0x00, 0x81, 0xae, 0x22, 0x3d, 0xf2, 0xa7, 0x78, 0x2a, 0x3c, 0xed, 0x67,
    0x44, 0xaa, 0x4c, 0x41, 0x4d, 0xff, 0xfb, 0x32, 0xc4, 0x20, 0x03, 0xc7, 0x8c, 0x5b, 0x2e, 0xdc,
    0xf4, 0x80, 0x00, 0x00, 0x00, 0x34, 0x80, 0x00, 0x00, 0x04, 0x45, 0x33, 0x2e, 0x31, 0x30, 0x30,
    0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa,
    0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa,
    0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa,
    0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa,
    0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa,
    0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa,
    0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa,
    0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa, 0xaa,
    0xaa, 0xaa,
};

test "Decoder decodes real ffmpeg 1 kHz MP3 with exact sample count, peak, 1 kHz tone, and seek" {
    const info = try parseMp3Header(&fixture_1khz_mp3);
    try std.testing.expectEqual(@as(u32, 44_100), info.sampleRateHz());
    try std.testing.expectEqual(@as(u8, 1), info.channels());
    try std.testing.expectEqual(VbrTagType.info, info.vbr.tag_type);
    try std.testing.expect(info.vbr.has_lame);
    try std.testing.expectEqual(@as(u16, 576), info.vbr.encoder_delay);
    try std.testing.expect(info.id3v2_size > 0);

    var dec: Decoder = .{};
    dec.initInPlace(info, &fixture_1khz_mp3, .{ .conceal_errors = false });

    var pcm16: [12_000]PcmFrameI16 = undefined;
    var total: usize = 0;
    while (total < pcm16.len) {
        const n = try dec.readPcmFramesI16(pcm16[total..]);
        if (n == 0) break;
        total += n;
    }
    try std.testing.expectEqual(@as(u32, 10), dec.frames_decoded);
    try std.testing.expectEqual(@as(usize, 11_520), total);
    try std.testing.expect(dec.isFinished());

    var peak: i32 = 0;
    for (pcm16[0..total]) |f| {
        try std.testing.expectEqual(f.left, f.right);
        const a: i32 = @intCast(@abs(@as(i32, f.left)));
        if (a > peak) peak = a;
    }
    try std.testing.expect(peak >= 3_500 and peak <= 4_500);

    // Inline DFT on steady-state window [2048..6144]: 1000 Hz bin must dominate 440 Hz and 2000 Hz.
    const win_start: usize = 2048;
    const win_len: usize = 4096;
    const sr_f: f64 = 44100.0;
    const freqs = [_]f64{ 1000.0, 440.0, 2000.0 };
    var mags: [3]f64 = .{ 0.0, 0.0, 0.0 };
    for (freqs, 0..) |freq, fi| {
        var re: f64 = 0.0;
        var im: f64 = 0.0;
        for (0..win_len) |n| {
            const s: f64 = @floatFromInt(pcm16[win_start + n].left);
            const ang = 2.0 * std.math.pi * freq * @as(f64, @floatFromInt(n)) / sr_f;
            re += s * @cos(ang);
            im += s * @sin(ang);
        }
        mags[fi] = re * re + im * im;
    }
    try std.testing.expect(mags[0] > mags[1] * 100.0);
    try std.testing.expect(mags[0] > mags[2] * 100.0);

    // Verify readPcmFramesI32 and readPcmWords match readPcmFramesI16 left-justified.
    dec.rewind();
    var pcm32: [64]PcmFrameI32 = undefined;
    try std.testing.expectEqual(@as(usize, 64), try dec.readPcmFramesI32(&pcm32));
    dec.rewind();
    var words: [128]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 128), try dec.readPcmWords(&words));
    for (0..64) |i| {
        try std.testing.expectEqual(@as(u32, @bitCast(pcm32[i].left)), words[i * 2]);
        try std.testing.expectEqual(@as(u32, @bitCast(pcm32[i].right)), words[i * 2 + 1]);
    }

    // Verify seekMs jumps mid-stream and decodes valid frames without error.
    try dec.seekMs(100);
    var seek_buf: [576]PcmFrameI16 = undefined;
    const sn = try dec.readPcmFramesI16(&seek_buf);
    try std.testing.expect(sn > 0);
}

test "Decoder rejects corrupt frames strictly and resyncs when conceal_errors is enabled" {
    var bad = fixture_1khz_mp3;
    const info = try parseMp3Header(&bad);
    // Corrupt frame 2 sync bytes (past first audio frame).
    const f0 = try parseFrameHeader(bad[info.audio_offset..]);
    const corrupt_pos = info.audio_offset + f0.frame_bytes;
    bad[corrupt_pos] = 0x00;
    bad[corrupt_pos + 1] = 0x00;

    var dec: Decoder = .{};
    dec.initInPlace(info, &bad, .{ .conceal_errors = false });
    // Frame 0 decodes fine, frame 1 hits NoSync cleanly.
    try std.testing.expect(try dec.decodeNextFrame());
    try std.testing.expectError(Mp3Error.NoSync, dec.decodeNextFrame());

    // With conceal_errors = true, decoder resyncs past the corrupt frame and finishes cleanly.
    dec.initInPlace(info, &bad, .{ .conceal_errors = true });
    var total_frames: u32 = 0;
    while (try dec.decodeNextFrame()) total_frames += 1;
    try std.testing.expect(dec.corrupt_frames >= 1);
    try std.testing.expect(total_frames >= 8);
}

test "parseVbrHeader rejects non-monotonic Xing TOC and seekByteOffset never underflows" {
    // Build a valid MPEG-1 Layer III 128 kbps 44.1 kHz stereo frame (417 bytes) carrying a
    // malformed Xing TOC where toc[11] < toc[10], plus trailing quality + LAME fields.
    var frame: [417]u8 = @splat(0);
    frame[0] = 0xFF;
    frame[1] = 0xFB;
    frame[2] = 0x90;
    frame[3] = 0x00;
    const hdr = try parseFrameHeader(&frame);
    const xing_off = hdr.mainDataOffset();
    @memcpy(frame[xing_off .. xing_off + 4], "Xing");
    // flags: frames (0x01) | bytes (0x02) | toc (0x04) | quality (0x08)
    std.mem.writeInt(u32, frame[xing_off + 4 ..][0..4], 0x0F, .big);
    std.mem.writeInt(u32, frame[xing_off + 8 ..][0..4], 500, .big);
    std.mem.writeInt(u32, frame[xing_off + 12 ..][0..4], 200_000, .big);
    const toc_off = xing_off + 16;
    for (0..100) |i| frame[toc_off + i] = @intCast((i * 255) / 100);
    // Inject non-monotonic dip at index 11.
    frame[toc_off + 10] = 80;
    frame[toc_off + 11] = 20;
    std.mem.writeInt(u32, frame[toc_off + 100 ..][0..4], 75, .big);

    const parsed = parseVbrHeader(&frame, hdr) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(VbrTagType.xing, parsed.tag_type);
    try std.testing.expect(parsed.has_frames);
    try std.testing.expectEqual(@as(u32, 500), parsed.total_frames);
    try std.testing.expect(parsed.has_bytes);
    try std.testing.expectEqual(@as(u32, 200_000), parsed.total_bytes);
    try std.testing.expect(!parsed.has_toc);
    try std.testing.expectEqual(@as(u32, 75), parsed.quality);

    // Defense-in-depth: even if a caller populates Mp3Info with a non-monotonic TOC directly,
    // seekByteOffset clamps fb < fa cleanly without unsigned underflow panic.
    var direct = Mp3Info{
        .first_frame = hdr,
        .vbr = parsed,
        .audio_offset = 1024,
        .audio_end = 201_024,
    };
    direct.vbr.has_toc = true;
    for (0..100) |i| direct.vbr.toc[i] = @intCast(i * 2);
    direct.vbr.toc[50] = 200;
    direct.vbr.toc[51] = 10;

    const dur = direct.durationMs();
    try std.testing.expect(dur > 0);
    const mid_ms = (dur * 505) / 1000; // 50.5% -> idx=50, frac=50, fb < fa
    const off = direct.seekByteOffset(mid_ms);
    try std.testing.expect(off >= direct.audio_offset and off <= direct.audio_end);
}
