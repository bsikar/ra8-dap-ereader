//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding RIFF/WAVE header parser and PCM frame streamer for
//! `bsikar/ra8-dap-ereader` (`/MUSIC/*.WAV` -> CPU0/CPU1 SSIE1 32-bit I2S).
//!
//! Supports:
//! - Standard integer PCM (`format = 1`: 16-bit, 24-bit, 32-bit, mono/stereo)
//! - IEEE 754 float PCM (`format = 3`: 32-bit float, mono/stereo)
//! - Arbitrary RIFF sub-chunks (`fmt `, `JUNK`, `LIST`, `fact`, `data`, etc.)
//!   with overflow-checked bounds and RIFF word-alignment padding.

const std = @import("std");

pub const min_sample_rate_hz: u32 = 8_000;
pub const max_sample_rate_hz: u32 = 768_000;

pub const WavError = error{
    TooShort,
    InvalidRiff,
    InvalidWave,
    UnsupportedFormat,
    InvalidFmtChunk,
    UnsupportedChannels,
    UnsupportedBitDepth,
    UnsupportedSampleRate,
    MissingFmtChunk,
    MissingDataChunk,
    CorruptChunk,
    TruncatedData,
};

pub const AudioFormat = enum(u16) {
    pcm = 1,
    ieee_float = 3,
};

/// Stereo 32-bit left-justified signed PCM frame ready for SSIE1 I2S TX FIFO.
pub const PcmFrameI32 = struct {
    left: i32,
    right: i32,
};

pub const WavInfo = struct {
    audio_format: AudioFormat,
    sample_rate_hz: u32,
    channels: u16,
    bits_per_sample: u16,
    block_align: u16,
    byte_rate: u32,
    data_offset: usize,
    data_len: usize,

    pub fn bytesPerSample(self: WavInfo) usize {
        return @as(usize, self.bits_per_sample) / 8;
    }

    pub fn frameBytes(self: WavInfo) usize {
        return @as(usize, self.channels) * self.bytesPerSample();
    }

    pub fn frameCount(self: WavInfo) usize {
        const fb = self.frameBytes();
        if (fb == 0) return 0;
        return self.data_len / fb;
    }

    pub fn durationMs(self: WavInfo) u32 {
        if (self.sample_rate_hz == 0) return 0;
        const ms: u64 = (@as(u64, self.frameCount()) * 1000) / self.sample_rate_hz;
        return @intCast(@min(ms, std.math.maxInt(u32)));
    }

    pub fn dataSlice(self: WavInfo, file_bytes: []const u8) WavError![]const u8 {
        const end = std.math.add(usize, self.data_offset, self.data_len) catch
            return WavError.TruncatedData;
        if (end > file_bytes.len) return WavError.TruncatedData;
        return file_bytes[self.data_offset..end];
    }
};

/// Parse a RIFF/WAVE container from `bytes`, validating `fmt ` and locating `data`.
pub fn parseWavHeader(bytes: []const u8) WavError!WavInfo {
    if (bytes.len < 12) return WavError.TooShort;
    if (!std.mem.eql(u8, bytes[0..4], "RIFF")) return WavError.InvalidRiff;
    const riff_size: usize = std.mem.readInt(u32, bytes[4..8], .little);
    if (riff_size < 4) return WavError.InvalidRiff;
    if (!std.mem.eql(u8, bytes[8..12], "WAVE")) return WavError.InvalidWave;

    const riff_end = std.math.add(usize, 8, riff_size) catch bytes.len;
    const scan_end = @min(bytes.len, riff_end);

    var has_fmt = false;
    var has_data = false;
    var audio_format: AudioFormat = .pcm;
    var channels: u16 = 0;
    var sample_rate_hz: u32 = 0;
    var byte_rate: u32 = 0;
    var block_align: u16 = 0;
    var bits_per_sample: u16 = 0;
    var data_offset: usize = 0;
    var data_len: usize = 0;

    var pos: usize = 12;
    while (pos < scan_end) {
        if (scan_end - pos < 8) return WavError.CorruptChunk;
        const chunk_id = bytes[pos .. pos + 4];
        const chunk_size: usize = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        const payload_start = pos + 8;
        const payload_end = std.math.add(usize, payload_start, chunk_size) catch
            return WavError.CorruptChunk;
        if (payload_end > bytes.len) {
            return if (std.mem.eql(u8, chunk_id, "data"))
                WavError.TruncatedData
            else
                WavError.CorruptChunk;
        }
        if (payload_end > scan_end) {
            return if (std.mem.eql(u8, chunk_id, "data"))
                WavError.TruncatedData
            else
                WavError.CorruptChunk;
        }

        if (std.mem.eql(u8, chunk_id, "fmt ")) {
            if (chunk_size < 16) return WavError.InvalidFmtChunk;
            const fmt_tag = std.mem.readInt(u16, bytes[payload_start..][0..2], .little);
            audio_format = switch (fmt_tag) {
                1 => .pcm,
                3 => .ieee_float,
                else => return WavError.UnsupportedFormat,
            };
            channels = std.mem.readInt(u16, bytes[payload_start + 2 ..][0..2], .little);
            sample_rate_hz = std.mem.readInt(u32, bytes[payload_start + 4 ..][0..4], .little);
            byte_rate = std.mem.readInt(u32, bytes[payload_start + 8 ..][0..4], .little);
            block_align = std.mem.readInt(u16, bytes[payload_start + 12 ..][0..2], .little);
            bits_per_sample = std.mem.readInt(u16, bytes[payload_start + 14 ..][0..2], .little);

            if (channels != 1 and channels != 2) return WavError.UnsupportedChannels;
            if (sample_rate_hz < min_sample_rate_hz or sample_rate_hz > max_sample_rate_hz) {
                return WavError.UnsupportedSampleRate;
            }
            const valid_depth = switch (audio_format) {
                .pcm => bits_per_sample == 16 or bits_per_sample == 24 or bits_per_sample == 32,
                .ieee_float => bits_per_sample == 32,
            };
            if (!valid_depth) return WavError.UnsupportedBitDepth;

            const expected_align: u16 = channels * (bits_per_sample / 8);
            if (block_align != expected_align) return WavError.InvalidFmtChunk;
            has_fmt = true;
        } else if (std.mem.eql(u8, chunk_id, "data")) {
            data_offset = payload_start;
            data_len = chunk_size;
            has_data = true;
        }

        if (has_fmt and has_data) break;

        const pad: usize = chunk_size & 1;
        const next_pos = std.math.add(usize, payload_end, pad) catch return WavError.CorruptChunk;
        pos = if (next_pos > scan_end and payload_end == scan_end) scan_end else next_pos;
    }

    if (!has_fmt) return WavError.MissingFmtChunk;
    if (!has_data) return WavError.MissingDataChunk;

    return .{
        .audio_format = audio_format,
        .sample_rate_hz = sample_rate_hz,
        .channels = channels,
        .bits_per_sample = bits_per_sample,
        .block_align = block_align,
        .byte_rate = byte_rate,
        .data_offset = data_offset,
        .data_len = data_len,
    };
}

fn decodeSampleI32(format: AudioFormat, bits_per_sample: u16, raw: []const u8) i32 {
    return switch (format) {
        .pcm => switch (bits_per_sample) {
            16 => @as(i32, std.mem.readInt(i16, raw[0..2], .little)) << 16,
            24 => blk: {
                const packed_u32: u32 = (@as(u32, raw[2]) << 24) |
                    (@as(u32, raw[1]) << 16) |
                    (@as(u32, raw[0]) << 8);
                break :blk @bitCast(packed_u32);
            },
            32 => std.mem.readInt(i32, raw[0..4], .little),
            else => 0,
        },
        .ieee_float => blk: {
            const bits = std.mem.readInt(u32, raw[0..4], .little);
            const f: f32 = @bitCast(bits);
            if (!std.math.isFinite(f)) break :blk 0;
            const d: f64 = std.math.clamp(@as(f64, f), -1.0, 1.0);
            if (d >= 1.0) break :blk std.math.maxInt(i32);
            if (d <= -1.0) break :blk std.math.minInt(i32);
            const scaled = std.math.clamp(d * 2147483648.0, -2147483648.0, 2147483647.0);
            break :blk @intFromFloat(scaled);
        },
    };
}

/// Decode one stereo left-justified 32-bit PCM frame at `frame_index` from
/// `file_bytes` (duplicating mono to both channels). Returns `null` at/past EOF.
pub fn readPcmFrameI32(info: WavInfo, file_bytes: []const u8, frame_index: usize) ?PcmFrameI32 {
    const bps = info.bytesPerSample();
    const frame_bytes = info.frameBytes();
    if (bps == 0 or frame_bytes == 0) return null;

    const rel_off = std.math.mul(usize, frame_index, frame_bytes) catch return null;
    const rel_end = std.math.add(usize, rel_off, frame_bytes) catch return null;
    if (rel_end > info.data_len) return null;

    const abs_off = std.math.add(usize, info.data_offset, rel_off) catch return null;
    const abs_end = std.math.add(usize, abs_off, frame_bytes) catch return null;
    if (abs_end > file_bytes.len) return null;

    const frame_raw = file_bytes[abs_off..abs_end];
    const left = decodeSampleI32(info.audio_format, info.bits_per_sample, frame_raw[0..bps]);
    const right = if (info.channels == 2)
        decodeSampleI32(info.audio_format, info.bits_per_sample, frame_raw[bps .. bps * 2])
    else
        left;
    return .{ .left = left, .right = right };
}

/// Stream up to `out.len` consecutive stereo `PcmFrameI32` frames starting at `start_frame`.
pub fn readPcmFramesI32(
    info: WavInfo,
    file_bytes: []const u8,
    start_frame: usize,
    out: []PcmFrameI32,
) usize {
    var count: usize = 0;
    while (count < out.len) : (count += 1) {
        const idx = std.math.add(usize, start_frame, count) catch break;
        out[count] = readPcmFrameI32(info, file_bytes, idx) orelse break;
    }
    return count;
}

fn buildTestWav(
    out: []u8,
    audio_format: u16,
    channels: u16,
    sample_rate_hz: u32,
    bits_per_sample: u16,
    extra_chunks: []const u8,
    pcm_data: []const u8,
) usize {
    const block_align: u16 = channels * (bits_per_sample / 8);
    const byte_rate: u32 = sample_rate_hz * block_align;
    var pos: usize = 0;
    @memcpy(out[pos .. pos + 4], "RIFF");
    pos += 8; // reserve size
    @memcpy(out[pos .. pos + 4], "WAVE");
    pos += 4;

    if (extra_chunks.len > 0) {
        @memcpy(out[pos .. pos + extra_chunks.len], extra_chunks);
        pos += extra_chunks.len;
    }

    @memcpy(out[pos .. pos + 4], "fmt ");
    std.mem.writeInt(u32, out[pos + 4 ..][0..4], 16, .little);
    std.mem.writeInt(u16, out[pos + 8 ..][0..2], audio_format, .little);
    std.mem.writeInt(u16, out[pos + 10 ..][0..2], channels, .little);
    std.mem.writeInt(u32, out[pos + 12 ..][0..4], sample_rate_hz, .little);
    std.mem.writeInt(u32, out[pos + 16 ..][0..4], byte_rate, .little);
    std.mem.writeInt(u16, out[pos + 20 ..][0..2], block_align, .little);
    std.mem.writeInt(u16, out[pos + 22 ..][0..2], bits_per_sample, .little);
    pos += 24;

    @memcpy(out[pos .. pos + 4], "data");
    std.mem.writeInt(u32, out[pos + 4 ..][0..4], @intCast(pcm_data.len), .little);
    pos += 8;
    @memcpy(out[pos .. pos + pcm_data.len], pcm_data);
    pos += pcm_data.len;

    std.mem.writeInt(u32, out[4..8], @intCast(pos - 8), .little);
    return pos;
}

test "parseWavHeader and readPcmFrameI32 decode 16-bit stereo PCM accurately" {
    var pcm: [8]u8 = undefined;
    // Frame 0: L = +32767 (0x7FFF), R = -32768 (-0x8000)
    std.mem.writeInt(i16, pcm[0..2], 32767, .little);
    std.mem.writeInt(i16, pcm[2..4], -32768, .little);
    // Frame 1: L = -1, R = +1000
    std.mem.writeInt(i16, pcm[4..6], -1, .little);
    std.mem.writeInt(i16, pcm[6..8], 1000, .little);

    var buf: [128]u8 = undefined;
    const len = buildTestWav(&buf, 1, 2, 44_100, 16, &.{}, &pcm);
    const info = try parseWavHeader(buf[0..len]);

    try std.testing.expectEqual(AudioFormat.pcm, info.audio_format);
    try std.testing.expectEqual(@as(u32, 44_100), info.sample_rate_hz);
    try std.testing.expectEqual(@as(u16, 2), info.channels);
    try std.testing.expectEqual(@as(u16, 16), info.bits_per_sample);
    try std.testing.expectEqual(@as(usize, 8), info.data_len);
    try std.testing.expectEqual(@as(usize, 2), info.frameCount());

    const f0 = readPcmFrameI32(info, buf[0..len], 0).?;
    try std.testing.expectEqual(@as(i32, 0x7FFF_0000), f0.left);
    try std.testing.expectEqual(std.math.minInt(i32), f0.right);

    const f1 = readPcmFrameI32(info, buf[0..len], 1).?;
    try std.testing.expectEqual(@as(i32, -65536), f1.left);
    try std.testing.expectEqual(@as(i32, 1000 << 16), f1.right);

    try std.testing.expectEqual(@as(?PcmFrameI32, null), readPcmFrameI32(info, buf[0..len], 2));
    try std.testing.expectEqual(@as(?PcmFrameI32, null), readPcmFrameI32(info, buf[0..len], std.math.maxInt(usize)));
}

test "parseWavHeader skips JUNK and odd-sized LIST chunks and decodes 24-bit stereo 96kHz PCM" {
    // JUNK (size 4) + LIST (odd size 5 + 1 pad byte = 6 payload bytes)
    var extras: [26]u8 = @splat(0);
    @memcpy(extras[0..4], "JUNK");
    std.mem.writeInt(u32, extras[4..8], 4, .little);
    @memcpy(extras[12..16], "LIST");
    std.mem.writeInt(u32, extras[16..20], 5, .little);
    @memcpy(extras[20..25], "INFO!");
    extras[25] = 0; // RIFF word-alignment pad byte

    // 24-bit stereo: L = +0x7FFFFF, R = -0x800000; Frame 1: L = -1, R = +1
    const pcm = [_]u8{
        0xFF, 0xFF, 0x7F, 0x00, 0x00, 0x80,
        0xFF, 0xFF, 0xFF, 0x01, 0x00, 0x00,
    };

    var buf: [256]u8 = undefined;
    const len = buildTestWav(&buf, 1, 2, 96_000, 24, &extras, &pcm);
    const info = try parseWavHeader(buf[0..len]);

    try std.testing.expectEqual(@as(u32, 96_000), info.sample_rate_hz);
    try std.testing.expectEqual(@as(u16, 24), info.bits_per_sample);
    try std.testing.expectEqual(@as(usize, 2), info.frameCount());

    var frames: [4]PcmFrameI32 = undefined;
    const n = readPcmFramesI32(info, buf[0..len], 0, &frames);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(i32, 0x7FFF_FF00), frames[0].left);
    try std.testing.expectEqual(std.math.minInt(i32), frames[0].right);
    try std.testing.expectEqual(@as(i32, -256), frames[1].left);
    try std.testing.expectEqual(@as(i32, 256), frames[1].right);
}

test "parseWavHeader and readPcmFrameI32 handle 32-bit mono integer PCM and 32-bit IEEE float" {
    var mono_pcm: [8]u8 = undefined;
    std.mem.writeInt(i32, mono_pcm[0..4], 123_456_789, .little);
    std.mem.writeInt(i32, mono_pcm[4..8], -987_654_321, .little);

    var buf: [128]u8 = undefined;
    const mono_len = buildTestWav(&buf, 1, 1, 48_000, 32, &.{}, &mono_pcm);
    const mono_info = try parseWavHeader(buf[0..mono_len]);
    try std.testing.expectEqual(@as(u16, 1), mono_info.channels);
    const mf0 = readPcmFrameI32(mono_info, buf[0..mono_len], 0).?;
    try std.testing.expectEqual(@as(i32, 123_456_789), mf0.left);
    try std.testing.expectEqual(@as(i32, 123_456_789), mf0.right);

    var flt_pcm: [24]u8 = undefined;
    const vals = [_]f32{ 1.0, -1.0, 0.5, -0.5, 2.5, std.math.nan(f32) };
    for (vals, 0..) |v, idx| {
        std.mem.writeInt(u32, flt_pcm[idx * 4 ..][0..4], @bitCast(v), .little);
    }
    const flt_len = buildTestWav(&buf, 3, 2, 192_000, 32, &.{}, &flt_pcm);
    const flt_info = try parseWavHeader(buf[0..flt_len]);
    try std.testing.expectEqual(AudioFormat.ieee_float, flt_info.audio_format);
    try std.testing.expectEqual(@as(u32, 192_000), flt_info.sample_rate_hz);

    const ff0 = readPcmFrameI32(flt_info, buf[0..flt_len], 0).?;
    try std.testing.expectEqual(std.math.maxInt(i32), ff0.left);
    try std.testing.expectEqual(std.math.minInt(i32), ff0.right);

    const ff1 = readPcmFrameI32(flt_info, buf[0..flt_len], 1).?;
    try std.testing.expectEqual(@as(i32, 1_073_741_824), ff1.left);
    try std.testing.expectEqual(@as(i32, -1_073_741_824), ff1.right);

    const ff2 = readPcmFrameI32(flt_info, buf[0..flt_len], 2).?;
    try std.testing.expectEqual(std.math.maxInt(i32), ff2.left);
    try std.testing.expectEqual(@as(i32, 0), ff2.right);
}

test "parseWavHeader rejects corrupt, overflowed, truncated, and unsupported WAV headers" {
    try std.testing.expectError(WavError.TooShort, parseWavHeader("RIFF"));

    var buf: [128]u8 = undefined;
    const pcm = [_]u8{ 0, 0, 0, 0 };
    const len = buildTestWav(&buf, 1, 2, 48_000, 16, &.{}, &pcm);

    // Bad RIFF / WAVE magic.
    var bad = buf;
    bad[0] = 'X';
    try std.testing.expectError(WavError.InvalidRiff, parseWavHeader(bad[0..len]));
    bad = buf;
    bad[8] = 'X';
    try std.testing.expectError(WavError.InvalidWave, parseWavHeader(bad[0..len]));

    // Unsupported format tag (ADPCM = 2) and 16-bit IEEE float.
    const adpcm_len = buildTestWav(&buf, 2, 2, 48_000, 16, &.{}, &pcm);
    try std.testing.expectError(WavError.UnsupportedFormat, parseWavHeader(buf[0..adpcm_len]));
    const flt16_len = buildTestWav(&buf, 3, 2, 48_000, 16, &.{}, &pcm);
    try std.testing.expectError(WavError.UnsupportedBitDepth, parseWavHeader(buf[0..flt16_len]));

    // Unsupported channels (6ch) and invalid sample rate (0 Hz).
    const ch6_len = buildTestWav(&buf, 1, 6, 48_000, 16, &.{}, &pcm);
    try std.testing.expectError(WavError.UnsupportedChannels, parseWavHeader(buf[0..ch6_len]));
    const sr0_len = buildTestWav(&buf, 1, 2, 0, 16, &.{}, &pcm);
    try std.testing.expectError(WavError.UnsupportedSampleRate, parseWavHeader(buf[0..sr0_len]));

    // Chunk size overflow attack (0xFFFF_FFFF) and truncated data chunk.
    const ok_len = buildTestWav(&buf, 1, 2, 48_000, 16, &.{}, &pcm);
    bad = buf;
    std.mem.writeInt(u32, bad[16..20], 0xFFFF_FFFF, .little);
    try std.testing.expectError(WavError.CorruptChunk, parseWavHeader(bad[0..ok_len]));
    try std.testing.expectError(WavError.TruncatedData, parseWavHeader(buf[0 .. ok_len - 1]));

    // Missing data chunk.
    const no_data = buf[0..36];
    bad = buf;
    std.mem.writeInt(u32, bad[4..8], 28, .little);
    try std.testing.expectError(WavError.MissingDataChunk, parseWavHeader(bad[0..no_data.len]));
}
