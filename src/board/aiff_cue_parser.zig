//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding AIFF/AIFC container parser and CUE sheet parser for
//! `bsikar/ra8-dap-ereader` (`/MUSIC/*.AIF`, `/MUSIC/*.AIFF`, `/MUSIC/*.CUE`).
//!
//! Supports:
//! - Standard IFF `FORM`/`AIFF` and `FORM`/`AIFC` containers with overflow-checked
//!   chunk traversal and IFF even-byte word-alignment padding.
//! - `COMM` chunk decoding including exact IEEE 754 80-bit extended big-endian
//!   sample rate decoding, 1-2 channels, 8/16/24/32-bit signed integer PCM, and
//!   AIFC `NONE`, `sowt` (little-endian), and `twos` (big-endian) encodings while
//!   rejecting unsupported compressed codecs cleanly.
//! - `SSND` chunk (`offset`, `block_size`) bounds-checked PCM readers producing
//!   stereo `PcmFrameI32` (left-justified for SSIE1), `PcmFrameI16`, and
//!   interleaved `u32` words for `PcmStagingRing.writePcmWords`.
//! - Bounded zero-heap CUE sheet parser (`PERFORMER`, `TITLE`, `FILE`,
//!   `TRACK NN AUDIO`, `INDEX 00/01 MM:SS:FF`) with 75 fps -> ms and sample-offset
//!   conversion and per-track duration calculation.

const std = @import("std");
const wav_parser = @import("wav_parser.zig");

pub const PcmFrameI32 = wav_parser.PcmFrameI32;

pub const PcmFrameI16 = struct {
    left: i16,
    right: i16,
};

pub const min_sample_rate_hz: u32 = wav_parser.min_sample_rate_hz;
pub const max_sample_rate_hz: u32 = wav_parser.max_sample_rate_hz;

pub const max_cue_tracks: usize = 99;
pub const max_cue_files: usize = 16;
pub const max_cue_text_len: usize = 64;
pub const max_cue_filename_len: usize = 128;
pub const cue_frames_per_sec: u64 = 75;

pub const AiffError = error{
    TooShort,
    InvalidForm,
    InvalidFormType,
    InvalidCommChunk,
    UnsupportedChannels,
    UnsupportedBitDepth,
    UnsupportedSampleRate,
    UnsupportedCompression,
    MissingCommChunk,
    MissingSsndChunk,
    InvalidSsndChunk,
    CorruptChunk,
    TruncatedData,
};

pub const FormType = enum {
    aiff,
    aifc,
};

pub const CompressionType = enum {
    none,
    sowt,
    twos,
};

pub const AiffInfo = struct {
    form_type: FormType,
    compression: CompressionType,
    channels: u16,
    num_sample_frames: u32,
    sample_size: u16,
    sample_rate_hz: u32,
    ssnd_offset: u32,
    ssnd_block_size: u32,
    data_offset: usize,
    data_len: usize,

    pub fn isLittleEndian(self: AiffInfo) bool {
        return self.compression == .sowt;
    }

    pub fn bytesPerSample(self: AiffInfo) usize {
        return @as(usize, self.sample_size) / 8;
    }

    pub fn frameBytes(self: AiffInfo) usize {
        return @as(usize, self.channels) * self.bytesPerSample();
    }

    pub fn frameCount(self: AiffInfo) usize {
        const fb = self.frameBytes();
        if (fb == 0) return 0;
        const avail = self.data_len / fb;
        return @min(@as(usize, self.num_sample_frames), avail);
    }

    pub fn durationMs(self: AiffInfo) u32 {
        if (self.sample_rate_hz == 0) return 0;
        const ms: u64 = (@as(u64, self.frameCount()) * 1000) / self.sample_rate_hz;
        return @intCast(@min(ms, std.math.maxInt(u32)));
    }

    pub fn dataSlice(self: AiffInfo, file_bytes: []const u8) AiffError![]const u8 {
        const end = std.math.add(usize, self.data_offset, self.data_len) catch
            return AiffError.TruncatedData;
        if (end > file_bytes.len) return AiffError.TruncatedData;
        return file_bytes[self.data_offset..end];
    }
};

/// Decode a big-endian IEEE 754 80-bit extended floating-point value to `f64`.
/// Returns `null` for NaN and Infinity.
pub fn decodeIeee80Extended(raw: *const [10]u8) ?f64 {
    const sign = (raw[0] & 0x80) != 0;
    const exp: u15 = (@as(u15, raw[0] & 0x7F) << 8) | raw[1];
    const mantissa: u64 = std.mem.readInt(u64, raw[2..10], .big);

    if (exp == 0x7FFF) return null;
    if (mantissa == 0) return if (sign) -0.0 else 0.0;

    const eff_exp: i32 = if (exp == 0) 1 - 16383 - 63 else @as(i32, exp) - 16383 - 63;
    const mag = std.math.scalbn(@as(f64, @floatFromInt(mantissa)), eff_exp);
    return if (sign) -mag else mag;
}

/// Exact integer-rounded sample-rate decoder for IEEE 754 80-bit extended
/// big-endian values used in AIFF/AIFC `COMM` chunks.
pub fn decodeIeee80SampleRateHz(raw: *const [10]u8) AiffError!u32 {
    const sign = (raw[0] & 0x80) != 0;
    const exp: u15 = (@as(u15, raw[0] & 0x7F) << 8) | raw[1];
    const mantissa: u64 = std.mem.readInt(u64, raw[2..10], .big);

    if (sign or exp == 0 or exp == 0x7FFF or mantissa == 0) {
        return AiffError.UnsupportedSampleRate;
    }
    // Require explicit integer bit set for valid normal extended floats.
    if ((mantissa & (@as(u64, 1) << 63)) == 0) {
        return AiffError.UnsupportedSampleRate;
    }

    const unbiased: i32 = @as(i32, exp) - 16383;
    // Sample rates in [8_000, 768_000] require 2^12 <= rate < 2^20.
    if (unbiased < 12 or unbiased > 20) {
        return AiffError.UnsupportedSampleRate;
    }

    const int_shift: u6 = @intCast(63 - unbiased);
    var rate: u64 = mantissa >> int_shift;
    if (int_shift > 0) {
        const half_bit: u64 = @as(u64, 1) << (int_shift - 1);
        if ((mantissa & half_bit) != 0) rate += 1;
    }

    if (rate < min_sample_rate_hz or rate > max_sample_rate_hz) {
        return AiffError.UnsupportedSampleRate;
    }
    return @intCast(rate);
}

/// Encode an integer sample rate (Hz) to big-endian IEEE 754 80-bit extended.
pub fn encodeIeee80SampleRate(rate_hz: u32) [10]u8 {
    var out: [10]u8 = @splat(0);
    if (rate_hz == 0) return out;
    const lz: u6 = @clz(rate_hz);
    const msb: u15 = 31 - @as(u15, lz);
    const exp: u15 = 16383 + msb;
    const mantissa: u64 = @as(u64, rate_hz) << @intCast(63 - msb);
    out[0] = @intCast((exp >> 8) & 0x7F);
    out[1] = @intCast(exp & 0xFF);
    std.mem.writeInt(u64, out[2..10], mantissa, .big);
    return out;
}

/// Parse an AIFF or AIFC container from `bytes`, validating `FORM`, `COMM`, and `SSND`.
pub fn parseAiffHeader(bytes: []const u8) AiffError!AiffInfo {
    if (bytes.len < 12) return AiffError.TooShort;
    if (!std.mem.eql(u8, bytes[0..4], "FORM")) return AiffError.InvalidForm;
    const form_size_u32 = std.mem.readInt(u32, bytes[4..8], .big);
    if (form_size_u32 < 4) return AiffError.InvalidForm;
    const form_end_u32 = std.math.add(u32, 8, form_size_u32) catch return AiffError.CorruptChunk;

    const form_type: FormType = if (std.mem.eql(u8, bytes[8..12], "AIFF"))
        .aiff
    else if (std.mem.eql(u8, bytes[8..12], "AIFC"))
        .aifc
    else
        return AiffError.InvalidFormType;

    const scan_end = @min(bytes.len, @as(usize, form_end_u32));

    var has_comm = false;
    var has_ssnd = false;
    var compression: CompressionType = .none;
    var channels: u16 = 0;
    var num_sample_frames: u32 = 0;
    var sample_size: u16 = 0;
    var sample_rate_hz: u32 = 0;
    var ssnd_offset: u32 = 0;
    var ssnd_block_size: u32 = 0;
    var data_offset: usize = 0;
    var data_len: usize = 0;

    var pos: usize = 12;
    while (pos < scan_end) {
        if (scan_end - pos < 8) return AiffError.CorruptChunk;
        const chunk_id = bytes[pos .. pos + 4];
        const chunk_size: usize = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .big);
        const payload_start = std.math.add(usize, pos, 8) catch return AiffError.CorruptChunk;
        const payload_end = std.math.add(usize, payload_start, chunk_size) catch
            return AiffError.CorruptChunk;

        if (payload_end > bytes.len or payload_end > scan_end) {
            return if (std.mem.eql(u8, chunk_id, "SSND"))
                AiffError.TruncatedData
            else
                AiffError.CorruptChunk;
        }

        if (std.mem.eql(u8, chunk_id, "COMM")) {
            const min_comm: usize = if (form_type == .aifc) 22 else 18;
            if (chunk_size < min_comm) return AiffError.InvalidCommChunk;

            channels = std.mem.readInt(u16, bytes[payload_start..][0..2], .big);
            num_sample_frames = std.mem.readInt(u32, bytes[payload_start + 2 ..][0..4], .big);
            sample_size = std.mem.readInt(u16, bytes[payload_start + 6 ..][0..2], .big);
            sample_rate_hz = try decodeIeee80SampleRateHz(bytes[payload_start + 8 ..][0..10]);

            if (channels != 1 and channels != 2) return AiffError.UnsupportedChannels;
            if (sample_size != 8 and sample_size != 16 and sample_size != 24 and sample_size != 32) {
                return AiffError.UnsupportedBitDepth;
            }

            if (form_type == .aifc) {
                const comp_id = bytes[payload_start + 18 ..][0..4];
                if (std.mem.eql(u8, comp_id, "NONE")) {
                    compression = .none;
                } else if (std.mem.eql(u8, comp_id, "sowt")) {
                    compression = .sowt;
                } else if (std.mem.eql(u8, comp_id, "twos")) {
                    compression = .twos;
                } else {
                    return AiffError.UnsupportedCompression;
                }
            } else {
                compression = .none;
            }
            has_comm = true;
        } else if (std.mem.eql(u8, chunk_id, "SSND")) {
            if (chunk_size < 8) return AiffError.InvalidSsndChunk;
            ssnd_offset = std.mem.readInt(u32, bytes[payload_start..][0..4], .big);
            ssnd_block_size = std.mem.readInt(u32, bytes[payload_start + 4 ..][0..4], .big);

            const pcm_start_rel = std.math.add(usize, 8, ssnd_offset) catch
                return AiffError.InvalidSsndChunk;
            if (pcm_start_rel > chunk_size) return AiffError.InvalidSsndChunk;

            data_offset = std.math.add(usize, payload_start, pcm_start_rel) catch
                return AiffError.InvalidSsndChunk;
            data_len = chunk_size - pcm_start_rel;
            has_ssnd = true;
        }

        if (has_comm and has_ssnd) break;

        const pad: usize = chunk_size & 1;
        const next_pos = std.math.add(usize, payload_end, pad) catch return AiffError.CorruptChunk;
        pos = if (next_pos > scan_end and payload_end == scan_end) scan_end else next_pos;
    }

    if (!has_comm) return AiffError.MissingCommChunk;
    if (!has_ssnd) {
        if (num_sample_frames > 0) return AiffError.MissingSsndChunk;
    } else {
        const frame_bytes: usize = @as(usize, channels) * (@as(usize, sample_size) / 8);
        const expected_bytes = std.math.mul(usize, num_sample_frames, frame_bytes) catch
            return AiffError.TruncatedData;
        if (data_len < expected_bytes) return AiffError.TruncatedData;
    }

    return .{
        .form_type = form_type,
        .compression = compression,
        .channels = channels,
        .num_sample_frames = num_sample_frames,
        .sample_size = sample_size,
        .sample_rate_hz = sample_rate_hz,
        .ssnd_offset = ssnd_offset,
        .ssnd_block_size = ssnd_block_size,
        .data_offset = data_offset,
        .data_len = data_len,
    };
}

fn decodeSampleI32(sample_size: u16, little_endian: bool, raw: []const u8) i32 {
    return switch (sample_size) {
        8 => blk: {
            const s: i8 = @bitCast(raw[0]);
            break :blk @as(i32, s) << 24;
        },
        16 => blk: {
            const s: i16 = if (little_endian)
                std.mem.readInt(i16, raw[0..2], .little)
            else
                std.mem.readInt(i16, raw[0..2], .big);
            break :blk @as(i32, s) << 16;
        },
        24 => blk: {
            const packed_u32: u32 = if (little_endian)
                (@as(u32, raw[2]) << 24) | (@as(u32, raw[1]) << 16) | (@as(u32, raw[0]) << 8)
            else
                (@as(u32, raw[0]) << 24) | (@as(u32, raw[1]) << 16) | (@as(u32, raw[2]) << 8);
            break :blk @bitCast(packed_u32);
        },
        32 => if (little_endian)
            std.mem.readInt(i32, raw[0..4], .little)
        else
            std.mem.readInt(i32, raw[0..4], .big),
        else => 0,
    };
}

/// Decode one stereo left-justified 32-bit PCM frame at `frame_index` from
/// `file_bytes` (duplicating mono to both channels). Returns `null` at/past EOF.
pub fn readPcmFrameI32(info: AiffInfo, file_bytes: []const u8, frame_index: usize) ?PcmFrameI32 {
    if (frame_index >= info.frameCount()) return null;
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
    const le = info.isLittleEndian();
    const left = decodeSampleI32(info.sample_size, le, frame_raw[0..bps]);
    const right = if (info.channels == 2)
        decodeSampleI32(info.sample_size, le, frame_raw[bps .. bps * 2])
    else
        left;
    return .{ .left = left, .right = right };
}

/// Stream up to `out.len` consecutive stereo `PcmFrameI32` frames starting at `start_frame`.
pub fn readPcmFramesI32(
    info: AiffInfo,
    file_bytes: []const u8,
    start_frame: usize,
    out: []PcmFrameI32,
) usize {
    var count: usize = 0;
    while (count < out.len) : (count += 1) {
        out[count] = readPcmFrameI32(info, file_bytes, start_frame + count) orelse break;
    }
    return count;
}

/// Decode one stereo 16-bit PCM frame at `frame_index` (duplicating mono to both channels).
pub fn readPcmFrameI16(info: AiffInfo, file_bytes: []const u8, frame_index: usize) ?PcmFrameI16 {
    const f32_pcm = readPcmFrameI32(info, file_bytes, frame_index) orelse return null;
    return .{
        .left = @intCast(f32_pcm.left >> 16),
        .right = @intCast(f32_pcm.right >> 16),
    };
}

/// Stream up to `out.len` consecutive stereo `PcmFrameI16` frames starting at `start_frame`.
pub fn readPcmFramesI16(
    info: AiffInfo,
    file_bytes: []const u8,
    start_frame: usize,
    out: []PcmFrameI16,
) usize {
    var count: usize = 0;
    while (count < out.len) : (count += 1) {
        out[count] = readPcmFrameI16(info, file_bytes, start_frame + count) orelse break;
    }
    return count;
}

/// Emit interleaved L/R left-justified `u32` words (even count) ready for
/// `PcmStagingRing.writePcmWords`. Returns the number of `u32` words written.
pub fn readPcmWords(
    info: AiffInfo,
    file_bytes: []const u8,
    start_frame: usize,
    out: []u32,
) usize {
    const max_frames = out.len / 2;
    var i: usize = 0;
    while (i < max_frames) : (i += 1) {
        const frame = readPcmFrameI32(info, file_bytes, start_frame + i) orelse break;
        out[i * 2] = @bitCast(frame.left);
        out[i * 2 + 1] = @bitCast(frame.right);
    }
    return i * 2;
}

pub const CueError = error{
    EmptySheet,
    NoTracks,
    TooManyTracks,
    TooManyFiles,
    InvalidTrackNumber,
    InvalidTimestamp,
    InvalidSyntax,
    MissingIndex01,
};

pub fn BoundedText(comptime cap: usize) type {
    return struct {
        const Self = @This();
        buf: [cap]u8 = @splat(0),
        len: u16 = 0,

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }

        /// Copy `value` truncated on a UTF-8 code-point boundary; control bytes become spaces.
        pub fn set(self: *Self, value: []const u8) void {
            var n: usize = @min(value.len, cap);
            while (n > 0 and n < value.len and (value[n] & 0xC0) == 0x80) n -= 1;
            for (value[0..n], 0..) |c, i| {
                self.buf[i] = if (c < 0x20 or c == 0x7F) ' ' else c;
            }
            self.len = @intCast(n);
        }
    };
}

pub const CueText = BoundedText(max_cue_text_len);
pub const CueFileName = BoundedText(max_cue_filename_len);

/// CD-DA `MM:SS:FF` timestamp (75 frames per second).
pub const CueTimestamp = struct {
    minutes: u16 = 0,
    seconds: u8 = 0,
    frames: u8 = 0,

    pub fn toFrames(self: CueTimestamp) u64 {
        return ((@as(u64, self.minutes) * 60) + @as(u64, self.seconds)) * cue_frames_per_sec +
            @as(u64, self.frames);
    }

    /// Convert to milliseconds using integer truncation `(frames * 1000) / 75`.
    pub fn toMs(self: CueTimestamp) u64 {
        return (self.toFrames() * 1000) / cue_frames_per_sec;
    }

    /// Convert to exact sample offset at `sample_rate_hz` (exact 588 samples/frame at 44.1 kHz).
    pub fn toSampleOffset(self: CueTimestamp, sample_rate_hz: u32) u64 {
        return (self.toFrames() * @as(u64, sample_rate_hz)) / cue_frames_per_sec;
    }
};

pub const CueTrack = struct {
    number: u8 = 0,
    file_index: u8 = 0,
    title: CueText = .{},
    performer: CueText = .{},
    has_index00: bool = false,
    index00: CueTimestamp = .{},
    has_index01: bool = false,
    index01: CueTimestamp = .{},
    duration_ms: u32 = 0,

    pub fn startMs(self: CueTrack) u64 {
        return self.index01.toMs();
    }

    pub fn startSample(self: CueTrack, sample_rate_hz: u32) u64 {
        return self.index01.toSampleOffset(sample_rate_hz);
    }

    pub fn effectivePerformer(self: *const CueTrack, sheet: *const CueSheet) []const u8 {
        if (!self.performer.isEmpty()) return self.performer.slice();
        return sheet.performer.slice();
    }
};

pub const CueSheet = struct {
    title: CueText = .{},
    performer: CueText = .{},
    files: [max_cue_files]CueFileName = @splat(.{}),
    file_count: u8 = 0,
    tracks: [max_cue_tracks]CueTrack = @splat(.{}),
    track_count: u8 = 0,

    pub fn trackSlice(self: *const CueSheet) []const CueTrack {
        return self.tracks[0..self.track_count];
    }

    pub fn fileName(self: *const CueSheet, file_index: u8) []const u8 {
        if (file_index >= self.file_count) return "";
        return self.files[file_index].slice();
    }

    /// Compute track durations for a single-file (or uniform duration) CUE sheet
    /// from subsequent `INDEX 01` timestamps and `total_file_duration_ms`.
    pub fn computeDurations(self: *CueSheet, total_file_duration_ms: u32) void {
        var i: usize = 0;
        while (i < self.track_count) : (i += 1) {
            const cur = &self.tracks[i];
            const start_ms = cur.index01.toMs();
            const end_ms: u64 = if (i + 1 < self.track_count and
                self.tracks[i + 1].file_index == cur.file_index)
                self.tracks[i + 1].index01.toMs()
            else
                total_file_duration_ms;

            const dur: u64 = if (end_ms > start_ms) end_ms - start_ms else 0;
            cur.duration_ms = @intCast(@min(dur, std.math.maxInt(u32)));
        }
    }

    /// Compute track durations for a multi-file CUE sheet given per-file durations (ms).
    pub fn computeFileDurations(self: *CueSheet, file_durations_ms: []const u32) void {
        var i: usize = 0;
        while (i < self.track_count) : (i += 1) {
            const cur = &self.tracks[i];
            const start_ms = cur.index01.toMs();
            const file_dur: u64 = if (cur.file_index < file_durations_ms.len)
                file_durations_ms[cur.file_index]
            else
                0;
            const end_ms: u64 = if (i + 1 < self.track_count and
                self.tracks[i + 1].file_index == cur.file_index)
                self.tracks[i + 1].index01.toMs()
            else
                file_dur;

            const dur: u64 = if (end_ms > start_ms) end_ms - start_ms else 0;
            cur.duration_ms = @intCast(@min(dur, std.math.maxInt(u32)));
        }
    }
};

fn trimAscii(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn nextToken(rest: []const u8) struct { token: []const u8, tail: []const u8 } {
    const trimmed = std.mem.trimStart(u8, rest, " \t");
    if (trimmed.len == 0) return .{ .token = "", .tail = "" };
    var end: usize = 0;
    while (end < trimmed.len and trimmed[end] != ' ' and trimmed[end] != '\t') : (end += 1) {}
    return .{ .token = trimmed[0..end], .tail = std.mem.trimStart(u8, trimmed[end..], " \t") };
}

fn parseArgString(rest: []const u8) CueError!struct { value: []const u8, tail: []const u8 } {
    const trimmed = std.mem.trimStart(u8, rest, " \t");
    if (trimmed.len == 0) return CueError.InvalidSyntax;
    if (trimmed[0] == '"') {
        const close_idx = std.mem.indexOfScalarPos(u8, trimmed, 1, '"') orelse
            return CueError.InvalidSyntax;
        return .{
            .value = trimmed[1..close_idx],
            .tail = std.mem.trimStart(u8, trimmed[close_idx + 1 ..], " \t"),
        };
    }
    const tok = nextToken(trimmed);
    return .{ .value = tok.token, .tail = tok.tail };
}

fn parseRestString(rest: []const u8) CueError![]const u8 {
    const trimmed = trimAscii(rest);
    if (trimmed.len == 0) return CueError.InvalidSyntax;
    if (trimmed[0] == '"') {
        const close_idx = std.mem.indexOfScalarPos(u8, trimmed, 1, '"') orelse
            return CueError.InvalidSyntax;
        return trimmed[1..close_idx];
    }
    return trimmed;
}

fn parseUnsignedDec(comptime T: type, s: []const u8) ?T {
    if (s.len == 0) return null;
    var acc: T = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        acc = std.math.mul(T, acc, 10) catch return null;
        acc = std.math.add(T, acc, @intCast(c - '0')) catch return null;
    }
    return acc;
}

/// Parse a `MM:SS:FF` CUE timestamp (`SS < 60`, `FF < 75`).
pub fn parseCueTimestamp(token: []const u8) CueError!CueTimestamp {
    const first_colon = std.mem.indexOfScalar(u8, token, ':') orelse
        return CueError.InvalidTimestamp;
    const second_colon = std.mem.indexOfScalarPos(u8, token, first_colon + 1, ':') orelse
        return CueError.InvalidTimestamp;
    if (std.mem.indexOfScalarPos(u8, token, second_colon + 1, ':') != null) {
        return CueError.InvalidTimestamp;
    }

    const mm_str = token[0..first_colon];
    const ss_str = token[first_colon + 1 .. second_colon];
    const ff_str = token[second_colon + 1 ..];

    if (ss_str.len != 2 or ff_str.len != 2 or mm_str.len < 1 or mm_str.len > 4) {
        return CueError.InvalidTimestamp;
    }

    const mm = parseUnsignedDec(u16, mm_str) orelse return CueError.InvalidTimestamp;
    const ss = parseUnsignedDec(u8, ss_str) orelse return CueError.InvalidTimestamp;
    const ff = parseUnsignedDec(u8, ff_str) orelse return CueError.InvalidTimestamp;

    if (ss >= 60 or ff >= cue_frames_per_sec) return CueError.InvalidTimestamp;
    return .{ .minutes = mm, .seconds = ss, .frames = ff };
}

/// Parse a CUE sheet into caller-owned `out` without heap allocation.
pub fn parseCueSheet(text: []const u8, out: *CueSheet) CueError!void {
    @memset(std.mem.asBytes(out), 0);

    // Strip optional UTF-8 BOM.
    var body = text;
    if (body.len >= 3 and body[0] == 0xEF and body[1] == 0xBB and body[2] == 0xBF) {
        body = body[3..];
    }
    if (trimAscii(body).len == 0) return CueError.EmptySheet;

    var cur_track_idx: ?usize = null;
    var skipping_non_audio = false;
    var cur_file_idx: u8 = 0;

    var line_it = std.mem.splitScalar(u8, body, '\n');
    while (line_it.next()) |raw_line| {
        const line = trimAscii(raw_line);
        if (line.len == 0) continue;

        const cmd = nextToken(line);
        if (cmd.token.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(cmd.token, "REM") or
            std.ascii.eqlIgnoreCase(cmd.token, "CATALOG") or
            std.ascii.eqlIgnoreCase(cmd.token, "CDTEXTFILE") or
            std.ascii.eqlIgnoreCase(cmd.token, "SONGWRITER") or
            std.ascii.eqlIgnoreCase(cmd.token, "ISRC") or
            std.ascii.eqlIgnoreCase(cmd.token, "FLAGS") or
            std.ascii.eqlIgnoreCase(cmd.token, "PREGAP") or
            std.ascii.eqlIgnoreCase(cmd.token, "POSTGAP"))
        {
            continue;
        }

        if (std.ascii.eqlIgnoreCase(cmd.token, "FILE")) {
            const arg = try parseArgString(cmd.tail);
            if (arg.value.len == 0) return CueError.InvalidSyntax;
            if (out.file_count >= max_cue_files) return CueError.TooManyFiles;
            cur_file_idx = out.file_count;
            out.files[cur_file_idx].set(arg.value);
            out.file_count += 1;
            continue;
        }

        if (std.ascii.eqlIgnoreCase(cmd.token, "TRACK")) {
            const num_tok = nextToken(cmd.tail);
            const type_tok = nextToken(num_tok.tail);
            if (num_tok.token.len == 0 or type_tok.token.len == 0) {
                return CueError.InvalidSyntax;
            }
            const track_num = parseUnsignedDec(u8, num_tok.token) orelse
                return CueError.InvalidTrackNumber;
            if (track_num == 0 or track_num > max_cue_tracks) {
                return CueError.InvalidTrackNumber;
            }
            if (!std.ascii.eqlIgnoreCase(type_tok.token, "AUDIO")) {
                skipping_non_audio = true;
                cur_track_idx = null;
                continue;
            }
            if (out.track_count >= max_cue_tracks) return CueError.TooManyTracks;
            skipping_non_audio = false;
            const idx: usize = out.track_count;
            out.tracks[idx].number = track_num;
            out.tracks[idx].file_index = cur_file_idx;
            out.track_count += 1;
            cur_track_idx = idx;
            continue;
        }

        if (skipping_non_audio) continue;

        if (std.ascii.eqlIgnoreCase(cmd.token, "TITLE")) {
            const val = try parseRestString(cmd.tail);
            if (cur_track_idx) |idx| {
                out.tracks[idx].title.set(val);
            } else {
                out.title.set(val);
            }
            continue;
        }

        if (std.ascii.eqlIgnoreCase(cmd.token, "PERFORMER")) {
            const val = try parseRestString(cmd.tail);
            if (cur_track_idx) |idx| {
                out.tracks[idx].performer.set(val);
            } else {
                out.performer.set(val);
            }
            continue;
        }

        if (std.ascii.eqlIgnoreCase(cmd.token, "INDEX")) {
            const idx_tok = nextToken(cmd.tail);
            const ts_tok = nextToken(idx_tok.tail);
            if (idx_tok.token.len == 0 or ts_tok.token.len == 0) {
                return CueError.InvalidSyntax;
            }
            const index_num = parseUnsignedDec(u8, idx_tok.token) orelse
                return CueError.InvalidSyntax;
            const ts = try parseCueTimestamp(ts_tok.token);
            if (cur_track_idx) |idx| {
                if (index_num == 0) {
                    out.tracks[idx].has_index00 = true;
                    out.tracks[idx].index00 = ts;
                } else if (index_num == 1) {
                    out.tracks[idx].has_index01 = true;
                    out.tracks[idx].index01 = ts;
                }
            }
            continue;
        }
    }

    if (out.track_count == 0) return CueError.NoTracks;
    for (out.tracks[0..out.track_count]) |tr| {
        if (!tr.has_index01) return CueError.MissingIndex01;
    }
}

fn buildTestAiff(
    out: []u8,
    form_type: *const [4]u8,
    compression: ?*const [4]u8,
    channels: u16,
    num_frames: u32,
    sample_size: u16,
    sample_rate_hz: u32,
    extra_chunks: []const u8,
    ssnd_offset: u32,
    pcm_bytes: []const u8,
) usize {
    const comm_size: u32 = if (compression != null) 22 else 18;
    const ssnd_payload_len: u32 = @intCast(8 + ssnd_offset + pcm_bytes.len);
    const ssnd_pad: usize = ssnd_payload_len & 1;
    const total_form: u32 = @intCast(4 + (8 + comm_size) + extra_chunks.len + (8 + ssnd_payload_len + ssnd_pad));

    var pos: usize = 0;
    @memcpy(out[pos..][0..4], "FORM");
    std.mem.writeInt(u32, out[pos + 4 ..][0..4], total_form, .big);
    @memcpy(out[pos + 8 ..][0..4], form_type);
    pos += 12;

    @memcpy(out[pos..][0..4], "COMM");
    std.mem.writeInt(u32, out[pos + 4 ..][0..4], comm_size, .big);
    std.mem.writeInt(u16, out[pos + 8 ..][0..2], channels, .big);
    std.mem.writeInt(u32, out[pos + 10 ..][0..4], num_frames, .big);
    std.mem.writeInt(u16, out[pos + 14 ..][0..2], sample_size, .big);
    const sr_ext = encodeIeee80SampleRate(sample_rate_hz);
    @memcpy(out[pos + 16 ..][0..10], &sr_ext);
    if (compression) |comp| {
        @memcpy(out[pos + 26 ..][0..4], comp);
    }
    pos += 8 + comm_size;

    if (extra_chunks.len > 0) {
        @memcpy(out[pos..][0..extra_chunks.len], extra_chunks);
        pos += extra_chunks.len;
    }

    @memcpy(out[pos..][0..4], "SSND");
    std.mem.writeInt(u32, out[pos + 4 ..][0..4], ssnd_payload_len, .big);
    std.mem.writeInt(u32, out[pos + 8 ..][0..4], ssnd_offset, .big);
    std.mem.writeInt(u32, out[pos + 12 ..][0..4], 0, .big);
    pos += 16;

    @memset(out[pos..][0..ssnd_offset], 0xAA);
    pos += ssnd_offset;

    @memcpy(out[pos..][0..pcm_bytes.len], pcm_bytes);
    pos += pcm_bytes.len;
    if (ssnd_pad != 0) {
        out[pos] = 0;
        pos += 1;
    }
    return pos;
}

test "IEEE 80-bit extended decoder decodes exact sample rates and rejects invalid floats" {
    // 44100 Hz = 0x400E AC44 0000 0000 0000
    const sr44100 = [_]u8{ 0x40, 0x0E, 0xAC, 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try std.testing.expectEqual(@as(u32, 44_100), try decodeIeee80SampleRateHz(&sr44100));
    try std.testing.expectApproxEqAbs(@as(f64, 44100.0), decodeIeee80Extended(&sr44100).?, 1e-9);

    // 48000 Hz = 0x400E BB80 0000 0000 0000
    const sr48000 = [_]u8{ 0x40, 0x0E, 0xBB, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try std.testing.expectEqual(@as(u32, 48_000), try decodeIeee80SampleRateHz(&sr48000));

    const rates = [_]u32{ 8_000, 11_025, 22_050, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 384_000, 768_000 };
    for (rates) |r| {
        const enc = encodeIeee80SampleRate(r);
        try std.testing.expectEqual(r, try decodeIeee80SampleRateHz(&enc));
        try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(r)), decodeIeee80Extended(&enc).?, 1e-6);
    }

    // Negative, zero, Inf, NaN, out-of-range rejected.
    var neg = sr44100;
    neg[0] |= 0x80;
    try std.testing.expectError(AiffError.UnsupportedSampleRate, decodeIeee80SampleRateHz(&neg));
    const zero: [10]u8 = @splat(0);
    try std.testing.expectError(AiffError.UnsupportedSampleRate, decodeIeee80SampleRateHz(&zero));
    const inf = [_]u8{ 0x7F, 0xFF, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try std.testing.expectEqual(@as(?f64, null), decodeIeee80Extended(&inf));
    try std.testing.expectError(AiffError.UnsupportedSampleRate, decodeIeee80SampleRateHz(&inf));
    const nan = [_]u8{ 0x7F, 0xFF, 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    try std.testing.expectEqual(@as(?f64, null), decodeIeee80Extended(&nan));
    try std.testing.expectError(AiffError.UnsupportedSampleRate, decodeIeee80SampleRateHz(&nan));
    const too_low = encodeIeee80SampleRate(4_000);
    try std.testing.expectError(AiffError.UnsupportedSampleRate, decodeIeee80SampleRateHz(&too_low));
}

test "parseAiffHeader and PCM readers decode 8/16/24/32-bit big-endian AIFF and sowt AIFC" {
    var buf: [256]u8 = undefined;

    // 16-bit big-endian stereo AIFF with odd-sized ANNO chunk and SSND offset = 4.
    var extra: [14]u8 = undefined;
    @memcpy(extra[0..4], "ANNO");
    std.mem.writeInt(u32, extra[4..8], 5, .big);
    @memcpy(extra[8..13], "HI-FI");
    extra[13] = 0; // pad byte

    var pcm16: [8]u8 = undefined;
    std.mem.writeInt(i16, pcm16[0..2], 0x7FFF, .big);
    std.mem.writeInt(i16, pcm16[2..4], -0x8000, .big);
    std.mem.writeInt(i16, pcm16[4..6], 1234, .big);
    std.mem.writeInt(i16, pcm16[6..8], -5678, .big);

    const len16 = buildTestAiff(&buf, "AIFF", null, 2, 2, 16, 44_100, &extra, 4, &pcm16);
    const info16 = try parseAiffHeader(buf[0..len16]);
    try std.testing.expectEqual(FormType.aiff, info16.form_type);
    try std.testing.expectEqual(@as(u32, 44_100), info16.sample_rate_hz);
    try std.testing.expectEqual(@as(usize, 2), info16.frameCount());
    try std.testing.expectEqual(@as(u32, 4), info16.ssnd_offset);

    var frames32: [4]PcmFrameI32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), readPcmFramesI32(info16, buf[0..len16], 0, &frames32));
    try std.testing.expectEqual(@as(i32, 0x7FFF_0000), frames32[0].left);
    try std.testing.expectEqual(std.math.minInt(i32), frames32[0].right);
    try std.testing.expectEqual(@as(i32, @as(i32, 1234) << 16), frames32[1].left);
    try std.testing.expectEqual(@as(i32, @as(i32, -5678) << 16), frames32[1].right);

    var frames16: [4]PcmFrameI16 = undefined;
    try std.testing.expectEqual(@as(usize, 2), readPcmFramesI16(info16, buf[0..len16], 0, &frames16));
    try std.testing.expectEqual(@as(i16, 0x7FFF), frames16[0].left);
    try std.testing.expectEqual(@as(i16, -0x8000), frames16[0].right);
    try std.testing.expectEqual(@as(i16, 1234), frames16[1].left);
    try std.testing.expectEqual(@as(i16, -5678), frames16[1].right);

    var words: [4]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 4), readPcmWords(info16, buf[0..len16], 0, &words));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, 0x7FFF_0000))), words[0]);

    // 24-bit AIFC sowt (little-endian) stereo at 96 kHz.
    const pcm24_le = [_]u8{ 0xFF, 0xFF, 0x7F, 0x00, 0x00, 0x80 };
    const len24 = buildTestAiff(&buf, "AIFC", "sowt", 2, 1, 24, 96_000, &.{}, 0, &pcm24_le);
    const info24 = try parseAiffHeader(buf[0..len24]);
    try std.testing.expectEqual(FormType.aifc, info24.form_type);
    try std.testing.expectEqual(CompressionType.sowt, info24.compression);
    try std.testing.expect(info24.isLittleEndian());
    const f24 = readPcmFrameI32(info24, buf[0..len24], 0).?;
    try std.testing.expectEqual(@as(i32, 0x7FFF_FF00), f24.left);
    try std.testing.expectEqual(std.math.minInt(i32), f24.right);

    // 8-bit signed mono AIFF (mono duplicated to L/R).
    const pcm8 = [_]u8{ 0x7F, 0x80 };
    const len8 = buildTestAiff(&buf, "AIFF", null, 1, 2, 8, 48_000, &.{}, 0, &pcm8);
    const info8 = try parseAiffHeader(buf[0..len8]);
    const f8_0 = readPcmFrameI32(info8, buf[0..len8], 0).?;
    const f8_1 = readPcmFrameI16(info8, buf[0..len8], 1).?;
    try std.testing.expectEqual(@as(i32, 0x7F00_0000), f8_0.left);
    try std.testing.expectEqual(@as(i32, 0x7F00_0000), f8_0.right);
    try std.testing.expectEqual(@as(i16, -32768), f8_1.left);
    try std.testing.expectEqual(@as(i16, -32768), f8_1.right);

    // 32-bit big-endian AIFC NONE.
    var pcm32: [8]u8 = undefined;
    std.mem.writeInt(i32, pcm32[0..4], 0x1234_5678, .big);
    std.mem.writeInt(i32, pcm32[4..8], -0x1234_5678, .big);
    const len32 = buildTestAiff(&buf, "AIFC", "NONE", 2, 1, 32, 192_000, &.{}, 0, &pcm32);
    const info32 = try parseAiffHeader(buf[0..len32]);
    const f32_0 = readPcmFrameI32(info32, buf[0..len32], 0).?;
    try std.testing.expectEqual(@as(i32, 0x1234_5678), f32_0.left);
    try std.testing.expectEqual(@as(i32, -0x1234_5678), f32_0.right);
}

test "parseAiffHeader rejects unsupported AIFC compression, overflowed chunks, and truncation" {
    var buf: [256]u8 = undefined;
    const pcm = [_]u8{ 0, 0, 0, 0 };

    try std.testing.expectError(AiffError.TooShort, parseAiffHeader("FORM"));

    const ima_len = buildTestAiff(&buf, "AIFC", "ima4", 2, 1, 16, 44_100, &.{}, 0, &pcm);
    try std.testing.expectError(AiffError.UnsupportedCompression, parseAiffHeader(buf[0..ima_len]));

    const ok_len = buildTestAiff(&buf, "AIFF", null, 2, 1, 16, 44_100, &.{}, 0, &pcm);
    try std.testing.expectError(AiffError.TruncatedData, parseAiffHeader(buf[0 .. ok_len - 1]));

    // Overflowed chunk size (0xFFFF_FFFF) inside COMM.
    var bad = buf;
    std.mem.writeInt(u32, bad[16..20], 0xFFFF_FFFF, .big);
    try std.testing.expectError(AiffError.CorruptChunk, parseAiffHeader(bad[0..ok_len]));

    // Overflowed FORM size (0xFFFF_FFFF) rejected cleanly.
    bad = buf;
    std.mem.writeInt(u32, bad[4..8], 0xFFFF_FFFF, .big);
    try std.testing.expectError(AiffError.CorruptChunk, parseAiffHeader(bad[0..ok_len]));

    // Invalid SSND offset > chunk payload.
    bad = buf;
    std.mem.writeInt(u32, bad[46..50], 0x0000_1000, .big);
    try std.testing.expectError(AiffError.InvalidSsndChunk, parseAiffHeader(bad[0..ok_len]));

    // Unsupported channels (4ch) and unsupported bit depth (12-bit).
    const zeros8: [8]u8 = @splat(0);
    const ch4_len = buildTestAiff(&buf, "AIFF", null, 4, 1, 16, 44_100, &.{}, 0, &zeros8);
    try std.testing.expectError(AiffError.UnsupportedChannels, parseAiffHeader(buf[0..ch4_len]));
    const b12_len = buildTestAiff(&buf, "AIFF", null, 2, 1, 12, 44_100, &.{}, 0, &pcm);
    try std.testing.expectError(AiffError.UnsupportedBitDepth, parseAiffHeader(buf[0..b12_len]));
}

test "parseCueSheet parses quoted/unquoted metadata, INDEX 00/01, sample offsets, and durations" {
    const sample_cue =
        "REM GENRE Jazz\r\n" ++
        "PERFORMER \"Miles Davis\"\r\n" ++
        "TITLE \"Kind of Blue\"\r\n" ++
        "FILE \"Kind of Blue.aiff\" AIFF\r\n" ++
        "  TRACK 01 AUDIO\r\n" ++
        "    TITLE \"So What\"\r\n" ++
        "    INDEX 01 00:00:00\r\n" ++
        "  TRACK 02 AUDIO\r\n" ++
        "    TITLE Freddie_Freeloader\r\n" ++
        "    PERFORMER \"Miles Davis Sextet\"\r\n" ++
        "    INDEX 00 09:20:37\r\n" ++
        "    INDEX 01 09:22:00\r\n" ++
        "  TRACK 03 AUDIO\r\n" ++
        "    TITLE \"Blue in Green\"\r\n" ++
        "    INDEX 01 19:08:50\r\n";

    var sheet: CueSheet = undefined;
    try parseCueSheet(sample_cue, &sheet);

    try std.testing.expectEqualStrings("Miles Davis", sheet.performer.slice());
    try std.testing.expectEqualStrings("Kind of Blue", sheet.title.slice());
    try std.testing.expectEqual(@as(u8, 1), sheet.file_count);
    try std.testing.expectEqualStrings("Kind of Blue.aiff", sheet.fileName(0));
    try std.testing.expectEqual(@as(u8, 3), sheet.track_count);

    const t1 = &sheet.tracks[0];
    try std.testing.expectEqual(@as(u8, 1), t1.number);
    try std.testing.expectEqualStrings("So What", t1.title.slice());
    try std.testing.expectEqualStrings("Miles Davis", t1.effectivePerformer(&sheet));
    try std.testing.expectEqual(@as(u64, 0), t1.startMs());
    try std.testing.expectEqual(@as(u64, 0), t1.startSample(44_100));

    const t2 = &sheet.tracks[1];
    try std.testing.expectEqualStrings("Freddie_Freeloader", t2.title.slice());
    try std.testing.expectEqualStrings("Miles Davis Sextet", t2.effectivePerformer(&sheet));
    try std.testing.expect(t2.has_index00);
    // 09:22:00 = 562 seconds = 562_000 ms = 24_784_200 samples @ 44100 Hz
    try std.testing.expectEqual(@as(u64, 562_000), t2.startMs());
    try std.testing.expectEqual(@as(u64, 562 * 44_100), t2.startSample(44_100));

    // 19:08:50 = (1148 * 75 + 50) = 86150 frames -> 50_656_200 samples @ 44100 Hz
    const t3 = &sheet.tracks[2];
    try std.testing.expectEqual(@as(u64, 86_150), t3.index01.toFrames());
    try std.testing.expectEqual(@as(u64, 86_150 * 588), t3.startSample(44_100));
    try std.testing.expectEqual(@as(u64, 1_148_666), t3.startMs());

    // Total album file duration: 24:45:00 = 1_485_000 ms
    sheet.computeDurations(1_485_000);
    try std.testing.expectEqual(@as(u32, 562_000), sheet.tracks[0].duration_ms);
    try std.testing.expectEqual(@as(u32, 1_148_666 - 562_000), sheet.tracks[1].duration_ms);
    try std.testing.expectEqual(@as(u32, 1_485_000 - 1_148_666), sheet.tracks[2].duration_ms);
}

test "parseCueSheet rejects malformed timestamps, missing INDEX 01, and empty sheets" {
    var sheet: CueSheet = undefined;
    try std.testing.expectError(CueError.EmptySheet, parseCueSheet("   \r\n\t", &sheet));
    try std.testing.expectError(CueError.InvalidTimestamp, parseCueTimestamp("01:60:00"));
    try std.testing.expectError(CueError.InvalidTimestamp, parseCueTimestamp("01:00:75"));
    try std.testing.expectError(CueError.InvalidTimestamp, parseCueTimestamp("01:02"));

    const missing_idx01 =
        "FILE album.aiff AIFF\n" ++
        "TRACK 01 AUDIO\n" ++
        "TITLE Intro\n" ++
        "INDEX 00 00:00:00\n";
    try std.testing.expectError(CueError.MissingIndex01, parseCueSheet(missing_idx01, &sheet));

    // Verify dirty CueSheet memory is cleanly zeroed in-place without stale fields leaking.
    @memset(std.mem.asBytes(&sheet), 0xAA);
    const tiny_cue =
        "FILE test.aiff AIFF\n" ++
        "TRACK 01 AUDIO\n" ++
        "INDEX 01 00:01:00\n";
    try parseCueSheet(tiny_cue, &sheet);
    try std.testing.expectEqual(@as(u8, 1), sheet.track_count);
    try std.testing.expectEqual(@as(u8, 1), sheet.file_count);
    try std.testing.expect(sheet.title.isEmpty());
    try std.testing.expect(sheet.performer.isEmpty());
    try std.testing.expect(!sheet.tracks[0].has_index00);
    try std.testing.expect(sheet.tracks[0].has_index01);
    try std.testing.expectEqual(@as(u64, 1_000), sheet.tracks[0].startMs());
}
