//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding FLAC lossless audio decoder for `bsikar/ra8-dap-ereader`
//! (`/MUSIC/*.FLAC` -> CPU0 decode -> `PcmStagingRing` -> CPU1 SSIE1 -> ES9039Q2M).
//!
//! Supports:
//! - Optional leading ID3v2 tag, `fLaC` marker, `STREAMINFO` (1-2 channels,
//!   8..24 bits per sample incl. 16/24-bit Hi-Res, 1..655350 Hz), skipping of
//!   every other metadata block, and bounded `VORBIS_COMMENT` TITLE/ARTIST/ALBUM.
//! - Frame sync `0xFFF8` (fixed blocksize) / `0xFFF9` (variable blocksize),
//!   every block size / sample rate / sample size code, independent, left-side,
//!   right-side and mid-side channel assignments, CRC-8 header and CRC-16 frame
//!   verification.
//! - CONSTANT, VERBATIM, FIXED (order 0..4) and LPC (order 1..32) subframes with
//!   wasted-bits shift, Rice (4-bit) / Rice2 (5-bit) partitioned residuals and
//!   escape (raw) partitions.
//! - Streaming `Decoder` emitting `wav_parser.PcmFrameI32` left-justified 32-bit
//!   stereo frames (mono duplicated) or interleaved `u32` words for
//!   `PcmStagingRing.writePcmWords`, sample-accurate seek, optional error
//!   concealment, and optional STREAMINFO MD5 verification.
//!
//! All decode state lives in caller-owned buffers: the planar sample buffer
//! must hold `requiredPlanarLen(info)` `i32` (channels * max block size).

const std = @import("std");
const wav_parser = @import("wav_parser.zig");

pub const PcmFrameI32 = wav_parser.PcmFrameI32;

pub const stream_marker = "fLaC";
pub const min_bits_per_sample: u8 = 8;
pub const max_bits_per_sample: u8 = 24;
pub const max_channels: u8 = 2;
pub const max_sample_rate_hz: u32 = 655_350;
pub const max_block_size: u32 = 65_535;
pub const max_lpc_order: u8 = 32;
pub const max_tag_len: usize = 64;
/// Upper bound on a single encoded frame (2 ch * 65535 * 25 bits + headers).
pub const max_frame_bytes: usize = 1 << 20;

pub const FlacError = error{
    TooShort,
    InvalidMarker,
    InvalidMetadata,
    MissingStreamInfo,
    UnsupportedChannels,
    UnsupportedBitDepth,
    UnsupportedSampleRate,
    InvalidBlockSize,
    LostSync,
    InvalidFrameHeader,
    BadHeaderCrc,
    BadFrameCrc,
    StreamInfoMismatch,
    InvalidSubframe,
    InvalidResidual,
    Truncated,
    BufferTooSmall,
    SeekOutOfRange,
};

pub const MetadataType = enum(u7) {
    streaminfo = 0,
    padding = 1,
    application = 2,
    seektable = 3,
    vorbis_comment = 4,
    cuesheet = 5,
    picture = 6,
    _,
};

pub const StreamInfo = struct {
    min_block_size: u16,
    max_block_size: u16,
    min_frame_size: u32,
    max_frame_size: u32,
    sample_rate_hz: u32,
    channels: u8,
    bits_per_sample: u8,
    /// Per-channel sample count (0 = unknown).
    total_samples: u64,
    md5: [16]u8,

    pub fn durationMs(self: StreamInfo) u32 {
        if (self.sample_rate_hz == 0) return 0;
        const ms = (self.total_samples * 1000) / self.sample_rate_hz;
        return @intCast(@min(ms, std.math.maxInt(u32)));
    }

    pub fn hasMd5(self: StreamInfo) bool {
        for (self.md5) |b| if (b != 0) return true;
        return false;
    }
};

pub const TagText = struct {
    buf: [max_tag_len]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const TagText) []const u8 {
        return self.buf[0..self.len];
    }

    /// Copy `value` (UTF-8) truncated on a code point boundary; control bytes become spaces.
    pub fn set(self: *TagText, value: []const u8) void {
        var n: usize = @min(value.len, max_tag_len);
        while (n > 0 and n < value.len and (value[n] & 0xC0) == 0x80) n -= 1;
        for (value[0..n], 0..) |c, i| self.buf[i] = if (c < 0x20 or c == 0x7F) ' ' else c;
        self.len = @intCast(n);
    }
};

pub const max_seek_points: usize = 32;
pub const SeekPoint = struct {
    sample_number: u64 = 0,
    stream_offset: u64 = 0,
    frame_samples: u16 = 0,
};

pub const FlacInfo = struct {
    stream: StreamInfo,
    /// Byte offset of the first audio frame inside the file.
    audio_offset: usize,
    has_vorbis_comment: bool = false,
    has_picture: bool = false,
    title: TagText = .{},
    artist: TagText = .{},
    album: TagText = .{},
    seek_points: [max_seek_points]SeekPoint = @splat(.{}),
    seek_point_count: u8 = 0,

    pub fn frameCount(self: FlacInfo) u64 {
        return self.stream.total_samples;
    }

    pub fn durationMs(self: FlacInfo) u32 {
        return self.stream.durationMs();
    }

    pub fn averageBitrateKbps(self: FlacInfo, file_bytes: usize) u32 {
        const dur = self.durationMs();
        if (dur == 0 or file_bytes <= self.audio_offset) return 0;
        const kbps: u64 = (@as(u64, file_bytes - self.audio_offset) * 8) / @as(u64, dur);
        return @intCast(@min(kbps, std.math.maxInt(u32)));
    }
};

pub const ChannelAssignment = enum(u8) {
    independent,
    left_side,
    right_side,
    mid_side,
};

pub const FrameHeader = struct {
    variable_blocksize: bool,
    block_size: u32,
    sample_rate_hz: u32,
    channels: u8,
    assignment: ChannelAssignment,
    bits_per_sample: u8,
    /// Frame number (fixed blocksize) or first sample number (variable blocksize).
    coded_number: u64,
    /// Header length in bytes including the trailing CRC-8.
    header_len: usize,

    /// Index of the first per-channel sample carried by this frame.
    pub fn firstSample(self: FrameHeader, si: *const StreamInfo) u64 {
        if (self.variable_blocksize) return self.coded_number;
        return self.coded_number * si.max_block_size;
    }
};

pub const DecodedFrame = struct {
    header: FrameHeader,
    /// Total encoded frame length (header .. CRC-16 inclusive).
    frame_len: usize,
};

const crc8_table: [256]u8 = blk: {
    @setEvalBranchQuota(4000);
    var t: [256]u8 = undefined;
    for (0..256) |i| {
        var c: u8 = @intCast(i);
        for (0..8) |_| c = if ((c & 0x80) != 0) (c *% 2) ^ 0x07 else c *% 2;
        t[i] = c;
    }
    break :blk t;
};

const crc16_table: [256]u16 = blk: {
    @setEvalBranchQuota(4000);
    var t: [256]u16 = undefined;
    for (0..256) |i| {
        var c: u16 = @as(u16, @intCast(i)) << 8;
        for (0..8) |_| c = if ((c & 0x8000) != 0) (c *% 2) ^ 0x8005 else c *% 2;
        t[i] = c;
    }
    break :blk t;
};

/// FLAC frame header CRC-8 (poly 0x07, init 0).
pub fn crc8(bytes: []const u8) u8 {
    var c: u8 = 0;
    for (bytes) |b| c = crc8_table[c ^ b];
    return c;
}

/// FLAC frame footer CRC-16 (poly 0x8005, init 0).
pub fn crc16(bytes: []const u8) u16 {
    var c: u16 = 0;
    for (bytes) |b| c = (c << 8) ^ crc16_table[@as(u8, @truncate(c >> 8)) ^ b];
    return c;
}

const BitReader = struct {
    data: []const u8,
    /// Bit position from the start of `data`.
    pos: usize = 0,

    fn readBits(self: *BitReader, n: u6) FlacError!u64 {
        if (n == 0) return 0;
        if (n > 56) return FlacError.InvalidSubframe;
        const byte_idx = self.pos >> 3;
        const bit_off: usize = self.pos & 7;
        const total: usize = bit_off + @as(usize, n);
        const nbytes: usize = (total + 7) >> 3;
        if (byte_idx + nbytes > self.data.len) return FlacError.Truncated;
        var acc: u64 = 0;
        for (self.data[byte_idx .. byte_idx + nbytes]) |b| acc = (acc << 8) | b;
        acc >>= @intCast(nbytes * 8 - total);
        self.pos += n;
        return acc & ((@as(u64, 1) << n) - 1);
    }

    /// Read an `n`-bit (1..56, incl. 33-bit stereo side) two's complement value.
    fn readSigned(self: *BitReader, n: u6) FlacError!i64 {
        if (n == 0 or n > 56) return FlacError.InvalidSubframe;
        const raw = try self.readBits(n);
        const sh: u6 = @intCast(64 - @as(u32, n));
        return @as(i64, @bitCast(raw << sh)) >> sh;
    }

    /// Count zero bits up to (and consuming) the terminating one bit.
    fn readUnary(self: *BitReader) FlacError!u32 {
        var count: u32 = 0;
        while (true) {
            const byte_idx = self.pos >> 3;
            if (byte_idx >= self.data.len) return FlacError.Truncated;
            const off: u3 = @intCast(self.pos & 7);
            const b: u8 = self.data[byte_idx] << off;
            if (b == 0) {
                const rem: u32 = 8 - @as(u32, off);
                count +|= rem;
                self.pos += rem;
            } else {
                const z: u32 = @clz(b);
                count +|= z;
                self.pos += z + 1;
                return count;
            }
        }
    }

    fn readRice(self: *BitReader, k: u6) FlacError!i64 {
        const q: u64 = try self.readUnary();
        if (q > (@as(u64, std.math.maxInt(u64)) >> k)) return FlacError.InvalidResidual;
        const low: u64 = try self.readBits(k);
        const v = (q << k) | low;
        return @bitCast((v >> 1) ^ (0 -% (v & 1)));
    }

    fn alignToByte(self: *BitReader) void {
        self.pos = (self.pos + 7) & ~@as(usize, 7);
    }
};

/// Length of a leading ID3v2 tag (0 when absent or malformed).
fn id3v2Len(bytes: []const u8) usize {
    if (bytes.len < 10 or !std.mem.eql(u8, bytes[0..3], "ID3")) return 0;
    var size: usize = 0;
    for (bytes[6..10]) |b| {
        if (b >= 0x80) return 0;
        size = (size << 7) | b;
    }
    const total = 10 + size + @as(usize, if ((bytes[5] & 0x10) != 0) 10 else 0);
    return if (total <= bytes.len) total else 0;
}

/// True when `bytes` starts with a FLAC stream (optionally behind an ID3v2 tag).
pub fn isFlac(bytes: []const u8) bool {
    const off = id3v2Len(bytes);
    return bytes.len >= off + 4 and std.mem.eql(u8, bytes[off .. off + 4], stream_marker);
}

/// Parse a 34-byte STREAMINFO body.
pub fn parseStreamInfo(body: []const u8) FlacError!StreamInfo {
    if (body.len < 34) return FlacError.InvalidMetadata;
    const b = body;
    var si: StreamInfo = .{
        .min_block_size = std.mem.readInt(u16, b[0..2], .big),
        .max_block_size = std.mem.readInt(u16, b[2..4], .big),
        .min_frame_size = std.mem.readInt(u24, b[4..7], .big),
        .max_frame_size = std.mem.readInt(u24, b[7..10], .big),
        .sample_rate_hz = (@as(u32, b[10]) << 12) | (@as(u32, b[11]) << 4) | (b[12] >> 4),
        .channels = ((b[12] >> 1) & 0x07) + 1,
        .bits_per_sample = (((b[12] & 0x01) << 4) | (b[13] >> 4)) + 1,
        .total_samples = (@as(u64, b[13] & 0x0F) << 32) | std.mem.readInt(u32, b[14..18], .big),
        .md5 = undefined,
    };
    @memcpy(&si.md5, b[18..34]);
    if (si.max_block_size < 16 or si.min_block_size > si.max_block_size)
        return FlacError.InvalidBlockSize;
    if (si.sample_rate_hz == 0 or si.sample_rate_hz > max_sample_rate_hz)
        return FlacError.UnsupportedSampleRate;
    if (si.channels > max_channels) return FlacError.UnsupportedChannels;
    if (si.bits_per_sample < min_bits_per_sample or si.bits_per_sample > max_bits_per_sample)
        return FlacError.UnsupportedBitDepth;
    return si;
}

fn readLe32(body: []const u8, pos: usize) ?usize {
    if (pos > body.len or body.len - pos < 4) return null;
    return std.mem.readInt(u32, body[pos..][0..4], .little);
}

/// Best-effort VORBIS_COMMENT parse (malformed comments never block playback).
fn parseVorbisComment(body: []const u8, info: *FlacInfo) void {
    info.has_vorbis_comment = true;
    var p: usize = 0;
    const vendor_len = readLe32(body, p) orelse return;
    p += 4;
    if (vendor_len > body.len - p) return;
    p += vendor_len;
    const count = readLe32(body, p) orelse return;
    p += 4;
    for (0..count) |_| {
        const len = readLe32(body, p) orelse return;
        p += 4;
        if (len > body.len - p) return;
        const entry = body[p .. p + len];
        p += len;
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const key = entry[0..eq];
        const val = entry[eq + 1 ..];
        const slot: ?*TagText = if (std.ascii.eqlIgnoreCase(key, "TITLE"))
            &info.title
        else if (std.ascii.eqlIgnoreCase(key, "ARTIST"))
            &info.artist
        else if (std.ascii.eqlIgnoreCase(key, "ALBUM"))
            &info.album
        else
            null;
        if (slot) |s| {
            if (s.len == 0) s.set(val);
        }
    }
}

/// Parse the FLAC container header: marker, STREAMINFO and all metadata blocks.
pub fn parseFlacHeader(bytes: []const u8) FlacError!FlacInfo {
    var pos = id3v2Len(bytes);
    if (bytes.len < pos + 4) return FlacError.TooShort;
    if (!std.mem.eql(u8, bytes[pos .. pos + 4], stream_marker)) return FlacError.InvalidMarker;
    pos += 4;
    var info: FlacInfo = .{ .stream = undefined, .audio_offset = 0 };
    var have_si = false;
    while (true) {
        if (bytes.len - pos < 4) return FlacError.TooShort;
        const hdr = bytes[pos];
        const last = (hdr & 0x80) != 0;
        const kind: MetadataType = @fromBackingInt(@intCast(@as(u7, @truncate(hdr))));
        const len: usize = std.mem.readInt(u24, bytes[pos + 1 ..][0..3], .big);
        pos += 4;
        if (bytes.len - pos < len) return FlacError.TooShort;
        const body = bytes[pos .. pos + len];
        if (!have_si) {
            if (kind != .streaminfo) return FlacError.MissingStreamInfo;
            info.stream = try parseStreamInfo(body);
            have_si = true;
        } else switch (kind) {
            .streaminfo => return FlacError.InvalidMetadata,
            .vorbis_comment => parseVorbisComment(body, &info),
            .seektable => {
                var sp: usize = 0;
                while (sp + 18 <= body.len and info.seek_point_count < max_seek_points) : (sp += 18) {
                    const sn = std.mem.readInt(u64, body[sp..][0..8], .big);
                    if (sn == std.math.maxInt(u64)) continue;
                    info.seek_points[info.seek_point_count] = .{
                        .sample_number = sn,
                        .stream_offset = std.mem.readInt(u64, body[sp + 8 ..][0..8], .big),
                        .frame_samples = std.mem.readInt(u16, body[sp + 16 ..][0..2], .big),
                    };
                    info.seek_point_count += 1;
                }
            },
            .picture => info.has_picture = true,
            else => if (@backingInt(kind) == 127) return FlacError.InvalidMetadata,
        }
        pos += len;
        if (last) break;
    }
    info.audio_offset = pos;
    return info;
}

inline fn byteAt(bytes: []const u8, pos: usize) FlacError!u8 {
    if (pos >= bytes.len) return FlacError.Truncated;
    return bytes[pos];
}

/// Parse and CRC-8 verify the frame header at the start of `bytes`.
pub fn parseFrameHeader(si: *const StreamInfo, bytes: []const u8) FlacError!FrameHeader {
    if (bytes.len < 2) return FlacError.Truncated;
    if (bytes[0] != 0xFF or (bytes[1] & 0xFE) != 0xF8) return FlacError.LostSync;
    const b2 = try byteAt(bytes, 2);
    const b3 = try byteAt(bytes, 3);
    const bs_code: u4 = @truncate(b2 >> 4);
    const sr_code: u4 = @truncate(b2);
    const ch_code: u4 = @truncate(b3 >> 4);
    const ss_code: u3 = @truncate(b3 >> 1);
    if ((b3 & 0x01) != 0) return FlacError.InvalidFrameHeader;
    const variable = (bytes[1] & 0x01) != 0;
    var pos: usize = 4;

    const first = try byteAt(bytes, pos);
    pos += 1;
    var extra: usize = 0;
    var number: u64 = first;
    if (first >= 0x80) {
        extra = @clz(~first) - 1;
        if (extra == 0 or extra > 6) return FlacError.InvalidFrameHeader;
        if (!variable and extra > 5) return FlacError.InvalidFrameHeader;
        number = first & (@as(u8, 0x7F) >> @intCast(extra + 1));
        for (0..extra) |_| {
            const c = try byteAt(bytes, pos);
            pos += 1;
            if ((c & 0xC0) != 0x80) return FlacError.InvalidFrameHeader;
            number = (number << 6) | (c & 0x3F);
        }
    }

    const block_size: u32 = switch (bs_code) {
        0 => return FlacError.InvalidFrameHeader,
        1 => 192,
        2...5 => @as(u32, 576) << (bs_code - 2),
        6 => blk: {
            const v = try byteAt(bytes, pos);
            pos += 1;
            break :blk @as(u32, v) + 1;
        },
        7 => blk: {
            const hi = try byteAt(bytes, pos);
            const lo = try byteAt(bytes, pos + 1);
            pos += 2;
            break :blk ((@as(u32, hi) << 8) | lo) + 1;
        },
        8...15 => @as(u32, 256) << (bs_code - 8),
    };
    if (block_size > max_block_size) return FlacError.InvalidBlockSize;

    const sample_rate_hz: u32 = switch (sr_code) {
        0 => si.sample_rate_hz,
        1 => 88_200,
        2 => 176_400,
        3 => 192_000,
        4 => 8_000,
        5 => 16_000,
        6 => 22_050,
        7 => 24_000,
        8 => 32_000,
        9 => 44_100,
        10 => 48_000,
        11 => 96_000,
        12 => blk: {
            const v = try byteAt(bytes, pos);
            pos += 1;
            break :blk @as(u32, v) * 1000;
        },
        13, 14 => blk: {
            const hi = try byteAt(bytes, pos);
            const lo = try byteAt(bytes, pos + 1);
            pos += 2;
            const v = (@as(u32, hi) << 8) | lo;
            break :blk if (sr_code == 13) v else v * 10;
        },
        15 => return FlacError.InvalidFrameHeader,
    };

    const bits: u8 = switch (ss_code) {
        0 => si.bits_per_sample,
        1 => 8,
        2 => 12,
        3 => return FlacError.InvalidFrameHeader,
        4 => 16,
        5 => 20,
        6 => 24,
        7 => 32,
    };

    var channels: u8 = 2;
    const assignment: ChannelAssignment = switch (ch_code) {
        0...7 => blk: {
            channels = @as(u8, ch_code) + 1;
            break :blk .independent;
        },
        8 => .left_side,
        9 => .right_side,
        10 => .mid_side,
        else => return FlacError.InvalidFrameHeader,
    };

    const crc = try byteAt(bytes, pos);
    if (crc8(bytes[0..pos]) != crc) return FlacError.BadHeaderCrc;
    if (channels != si.channels or bits != si.bits_per_sample or sample_rate_hz != si.sample_rate_hz)
        return FlacError.StreamInfoMismatch;

    return .{
        .variable_blocksize = variable,
        .block_size = block_size,
        .sample_rate_hz = sample_rate_hz,
        .channels = channels,
        .assignment = assignment,
        .bits_per_sample = bits,
        .coded_number = number,
        .header_len = pos + 1,
    };
}

const ResidualReader = struct {
    param_bits: u6,
    escape: u64,
    part_len: usize,
    part_rem: usize = 0,
    is_escape: bool = false,
    k_or_nbits: u6 = 0,

    fn init(br: *BitReader, block_len: usize, order: usize) FlacError!ResidualReader {
        const method = try br.readBits(2);
        if (method > 1) return FlacError.InvalidResidual;
        const part_order: u5 = @intCast(try br.readBits(4));
        const part_len = block_len >> part_order;
        if ((part_len << part_order) != block_len or part_len < order) return FlacError.InvalidResidual;
        var self: ResidualReader = .{
            .param_bits = if (method == 0) 4 else 5,
            .escape = if (method == 0) 15 else 31,
            .part_len = part_len,
            .part_rem = part_len - order,
        };
        try self.beginPartition(br);
        return self;
    }

    fn beginPartition(self: *ResidualReader, br: *BitReader) FlacError!void {
        const k = try br.readBits(self.param_bits);
        if (k == self.escape) {
            self.is_escape = true;
            self.k_or_nbits = @intCast(try br.readBits(5));
        } else {
            self.is_escape = false;
            self.k_or_nbits = @intCast(k);
        }
    }

    fn next(self: *ResidualReader, br: *BitReader) FlacError!i64 {
        if (self.part_rem == 0) {
            try self.beginPartition(br);
            self.part_rem = self.part_len;
        }
        self.part_rem -= 1;
        if (self.is_escape) {
            return if (self.k_or_nbits == 0) 0 else try br.readSigned(self.k_or_nbits);
        }
        return try br.readRice(self.k_or_nbits);
    }
};

inline fn shiftWasted(sample: i64, wasted: u5) i64 {
    return @bitCast(@as(u64, @bitCast(sample)) << wasted);
}

inline fn emitSubframeSample(out: []i32, mid_ch: ?[]i32, i: usize, sample: i64) void {
    if (mid_ch) |mid| {
        const m64: i64 = mid[i];
        const mid2: i64 = (m64 * 2) | (sample & 1);
        mid[i] = @truncate((mid2 +% sample) >> 1);
        out[i] = @truncate((mid2 -% sample) >> 1);
    } else {
        out[i] = @truncate(sample);
    }
}

fn decodeSubframe(br: *BitReader, out: []i32, subframe_bits: u8, mid_ch: ?[]i32) FlacError!void {
    if (try br.readBits(1) != 0) return FlacError.InvalidSubframe;
    const kind: u8 = @intCast(try br.readBits(6));
    var wasted_u32: u32 = 0;
    if (try br.readBits(1) == 1) {
        wasted_u32 = (try br.readUnary()) +| 1;
        if (wasted_u32 >= subframe_bits or wasted_u32 >= 32) return FlacError.InvalidSubframe;
    }
    const wasted: u5 = @intCast(wasted_u32);
    const bits: u6 = @intCast(subframe_bits - wasted_u32);
    switch (kind) {
        0 => {
            const v = shiftWasted(try br.readSigned(bits), wasted);
            for (0..out.len) |i| emitSubframeSample(out, mid_ch, i, v);
        },
        1 => {
            for (0..out.len) |i| {
                emitSubframeSample(out, mid_ch, i, shiftWasted(try br.readSigned(bits), wasted));
            }
        },
        8...12 => {
            const order: usize = kind - 8;
            if (order > out.len) return FlacError.InvalidSubframe;
            var hist: [max_lpc_order]i64 = @splat(0);
            for (0..order) |i| {
                const s = try br.readSigned(bits);
                hist[i & 31] = s;
                emitSubframeSample(out, mid_ch, i, shiftWasted(s, wasted));
            }
            var rr = try ResidualReader.init(br, out.len, order);
            for (order..out.len) |i| {
                const a: i64 = if (order >= 1) hist[(i - 1) & 31] else 0;
                const b: i64 = if (order >= 2) hist[(i - 2) & 31] else 0;
                const c: i64 = if (order >= 3) hist[(i - 3) & 31] else 0;
                const d: i64 = if (order >= 4) hist[(i - 4) & 31] else 0;
                const pred: i64 = switch (order) {
                    0 => 0,
                    1 => a,
                    2 => 2 *% a -% b,
                    3 => 3 *% a -% 3 *% b +% c,
                    else => 4 *% a -% 6 *% b +% 4 *% c -% d,
                };
                const s = (try rr.next(br)) +% pred;
                hist[i & 31] = s;
                emitSubframeSample(out, mid_ch, i, shiftWasted(s, wasted));
            }
        },
        32...63 => {
            const order: usize = kind - 31;
            if (order > out.len) return FlacError.InvalidSubframe;
            var hist: [max_lpc_order]i64 = @splat(0);
            for (0..order) |i| {
                const s = try br.readSigned(bits);
                hist[i & 31] = s;
                emitSubframeSample(out, mid_ch, i, shiftWasted(s, wasted));
            }
            const precision: u6 = @intCast((try br.readBits(4)) + 1);
            if (precision == 16) return FlacError.InvalidSubframe;
            const shift_i = try br.readSigned(5);
            if (shift_i < 0) return FlacError.InvalidSubframe;
            const shift: u6 = @intCast(shift_i);
            var coefs: [max_lpc_order]i32 = undefined;
            for (coefs[0..order]) |*q| q.* = @intCast(try br.readSigned(precision));
            var rr = try ResidualReader.init(br, out.len, order);
            for (order..out.len) |i| {
                var sum: i64 = 0;
                for (coefs[0..order], 1..) |q, j| {
                    sum +%= @as(i64, q) *% hist[(i - j) & 31];
                }
                const s = (try rr.next(br)) +% (sum >> shift);
                hist[i & 31] = s;
                emitSubframeSample(out, mid_ch, i, shiftWasted(s, wasted));
            }
        },
        else => return FlacError.InvalidSubframe,
    }
}

fn decorrelate(assignment: ChannelAssignment, ch0: []i32, ch1: []i32) void {
    switch (assignment) {
        .independent => {},
        .left_side => for (ch0, ch1) |l, *s| {
            s.* = @truncate(@as(i64, l) -% @as(i64, s.*));
        },
        .right_side => for (ch0, ch1) |*s, r| {
            s.* = @truncate(@as(i64, s.*) +% @as(i64, r));
        },
        .mid_side => for (ch0, ch1) |*m, *s| {
            const side: i64 = s.*;
            const mid2: i64 = (@as(i64, m.*) * 2) | (side & 1);
            m.* = @truncate((mid2 +% side) >> 1);
            s.* = @truncate((mid2 -% side) >> 1);
        },
    }
}

/// Decode one complete frame at the start of `bytes` into `planar`
/// (channel `c` occupies `planar[c * block_size ..][0..block_size]`).
pub fn decodeFrame(si: *const StreamInfo, bytes: []const u8, planar: []i32) FlacError!DecodedFrame {
    const data = bytes[0..@min(bytes.len, max_frame_bytes)];
    const hdr = try parseFrameHeader(si, data);
    const bs: usize = hdr.block_size;
    if (planar.len < bs * hdr.channels) return FlacError.BufferTooSmall;
    var br: BitReader = .{ .data = data, .pos = hdr.header_len * 8 };
    for (0..hdr.channels) |c| {
        const side = switch (hdr.assignment) {
            .independent => false,
            .left_side, .mid_side => c == 1,
            .right_side => c == 0,
        };
        const mid_ch: ?[]i32 = if (hdr.channels == 2 and hdr.assignment == .mid_side and c == 1)
            planar[0..bs]
        else
            null;
        try decodeSubframe(&br, planar[c * bs ..][0..bs], hdr.bits_per_sample + @intFromBool(side), mid_ch);
    }
    br.alignToByte();
    const crc_pos = br.pos >> 3;
    if (data.len < crc_pos + 2) return FlacError.Truncated;
    if (crc16(data[0..crc_pos]) != std.mem.readInt(u16, data[crc_pos..][0..2], .big))
        return FlacError.BadFrameCrc;
    if (hdr.channels == 2 and hdr.assignment != .mid_side) {
        decorrelate(hdr.assignment, planar[0..bs], planar[bs .. 2 * bs]);
    }
    return .{ .header = hdr, .frame_len = crc_pos + 2 };
}

/// Offset of the next frame header (sync + valid fields + CRC-8) at or after `start`.
pub fn findNextFrame(si: *const StreamInfo, bytes: []const u8, start: usize) ?usize {
    var i = start;
    while (i + 1 < bytes.len) : (i += 1) {
        i = std.mem.indexOfScalarPos(u8, bytes, i, 0xFF) orelse return null;
        if (i + 1 >= bytes.len) return null;
        if ((bytes[i + 1] & 0xFE) != 0xF8) continue;
        if (parseFrameHeader(si, bytes[i..])) |_| return i else |_| {}
    }
    return null;
}

/// Planar `i32` sample buffer length required by `Decoder` for this stream.
pub fn requiredPlanarLen(info: *const FlacInfo) usize {
    return @as(usize, info.stream.channels) * info.stream.max_block_size;
}

inline fn justify(sample: i32, shift: u5) i32 {
    return @bitCast(@as(u32, @bitCast(sample)) << shift);
}

pub const DecoderOptions = struct {
    /// Hash decoded PCM and compare against STREAMINFO MD5 at end of stream.
    verify_md5: bool = false,
    /// Skip corrupt frames (bad CRC / invalid subframe) by resyncing instead of erroring.
    conceal_errors: bool = false,
};

pub const Md5Status = enum { unchecked, no_reference, match, mismatch };

/// Streaming whole-file decoder over caller-owned file bytes and planar buffer.
pub const Decoder = struct {
    info: FlacInfo,
    file: []const u8,
    planar: []i32,
    options: DecoderOptions,
    /// Byte offset of the next frame to decode.
    pos: usize,
    /// Valid samples per channel in the current block and planar channel stride.
    block_size: u32 = 0,
    stride: u32 = 0,
    block_pos: u32 = 0,
    /// Per-channel samples emitted (== absolute playback position).
    samples_out: u64 = 0,
    frames_decoded: u32 = 0,
    corrupt_frames: u32 = 0,
    finished: bool = false,
    md5_valid: bool,
    md5: std.crypto.hash.Md5,

    pub fn init(file: []const u8, planar: []i32, options: DecoderOptions) FlacError!Decoder {
        const info = try parseFlacHeader(file);
        if (planar.len < requiredPlanarLen(&info)) return FlacError.BufferTooSmall;
        return .{
            .info = info,
            .file = file,
            .planar = planar,
            .options = options,
            .pos = info.audio_offset,
            .md5_valid = options.verify_md5,
            .md5 = std.crypto.hash.Md5.init(.{}),
        };
    }

    pub fn rewind(self: *Decoder) void {
        self.pos = self.info.audio_offset;
        self.block_size = 0;
        self.block_pos = 0;
        self.samples_out = 0;
        self.frames_decoded = 0;
        self.finished = false;
        self.md5_valid = self.options.verify_md5;
        self.md5 = std.crypto.hash.Md5.init(.{});
    }

    pub fn isFinished(self: *const Decoder) bool {
        return self.finished;
    }

    fn hashBlock(self: *Decoder) void {
        const bytes_per: usize = (@as(usize, self.info.stream.bits_per_sample) + 7) / 8;
        const ch: usize = self.info.stream.channels;
        var tmp: [96]u8 = undefined;
        var t: usize = 0;
        for (0..self.block_size) |i| {
            for (0..ch) |c| {
                const s: u32 = @bitCast(self.planar[c * self.stride + i]);
                for (0..bytes_per) |b| {
                    tmp[t] = @truncate(s >> @intCast(8 * b));
                    t += 1;
                }
                if (t + 8 > tmp.len) {
                    self.md5.update(tmp[0..t]);
                    t = 0;
                }
            }
        }
        self.md5.update(tmp[0..t]);
    }

    /// Decode the next frame into the planar buffer; false at end of stream.
    fn nextBlock(self: *Decoder) FlacError!bool {
        const si = &self.info.stream;
        while (!self.finished) {
            const total = si.total_samples;
            if ((total != 0 and self.samples_out >= total) or self.pos >= self.file.len) break;
            const frame = decodeFrame(si, self.file[self.pos..], self.planar) catch |err| switch (err) {
                FlacError.LostSync,
                FlacError.BadHeaderCrc,
                FlacError.BadFrameCrc,
                FlacError.InvalidFrameHeader,
                FlacError.InvalidSubframe,
                FlacError.InvalidResidual,
                => {
                    const next = findNextFrame(si, self.file, self.pos + 1) orelse break;
                    if (!self.options.conceal_errors) return err;
                    self.corrupt_frames += 1;
                    self.md5_valid = false;
                    self.pos = next;
                    // Keep the playback position aligned with the resynced frame.
                    if (parseFrameHeader(si, self.file[next..])) |h| {
                        self.samples_out = @max(self.samples_out, h.firstSample(si));
                    } else |_| {}
                    continue;
                },
                else => return err,
            };
            self.pos += frame.frame_len;
            var bs: u64 = frame.header.block_size;
            if (total != 0) bs = @min(bs, total - self.samples_out);
            self.block_size = @intCast(bs);
            self.stride = frame.header.block_size;
            self.block_pos = 0;
            self.frames_decoded += 1;
            if (self.md5_valid) self.hashBlock();
            return true;
        }
        self.finished = true;
        return false;
    }

    /// Emit up to `out.len` left-justified stereo frames (mono duplicated to both
    /// channels), exactly like `wav_parser.readPcmFramesI32`. Returns 0 at EOF.
    /// A decode error after some frames were emitted is reported on the next call.
    pub fn readPcmFramesI32(self: *Decoder, out: []PcmFrameI32) FlacError!usize {
        const shift: u5 = @intCast(32 - @as(u32, self.info.stream.bits_per_sample));
        var n: usize = 0;
        while (n < out.len) {
            if (self.block_pos >= self.block_size) {
                const more = self.nextBlock() catch |err| {
                    if (n > 0) break;
                    return err;
                };
                if (!more) break;
                continue;
            }
            const take: usize = @min(self.block_size - self.block_pos, out.len - n);
            const left = self.planar[self.block_pos..][0..take];
            const right = if (self.info.stream.channels == 2)
                self.planar[self.stride + self.block_pos ..][0..take]
            else
                left;
            for (out[n..][0..take], left, right) |*f, l, r| {
                f.* = .{ .left = justify(l, shift), .right = justify(r, shift) };
            }
            n += take;
            self.block_pos += @intCast(take);
            self.samples_out += take;
        }
        return n;
    }

    /// Emit interleaved L/R left-justified `u32` words (even count) ready for
    /// `PcmStagingRing.writePcmWords`. Returns the number of words written.
    pub fn readPcmWords(self: *Decoder, out: []u32) FlacError!usize {
        var chunk: [32]PcmFrameI32 = undefined;
        var w: usize = 0;
        while (out.len - w >= 2) {
            const want = @min(chunk.len, (out.len - w) / 2);
            const got = try self.readPcmFramesI32(chunk[0..want]);
            for (chunk[0..got]) |f| {
                out[w] = @bitCast(f.left);
                out[w + 1] = @bitCast(f.right);
                w += 2;
            }
            if (got < want) break;
        }
        return w;
    }

    /// Sample-accurate seek: scan frame headers for the frame containing
    /// `target`, then decode and discard up to it. Disables MD5 verification.
    pub fn seekToSample(self: *Decoder, target: u64) FlacError!void {
        const si = &self.info.stream;
        if (si.total_samples != 0 and target >= si.total_samples) return FlacError.SeekOutOfRange;
        var best = self.info.audio_offset;
        var best_first: u64 = 0;
        for (self.info.seek_points[0..self.info.seek_point_count]) |sp| {
            if (sp.sample_number <= target and sp.sample_number >= best_first) {
                const cand = self.info.audio_offset +| @as(usize, @intCast(@min(sp.stream_offset, std.math.maxInt(usize))));
                if (cand < self.file.len) {
                    best = cand;
                    best_first = sp.sample_number;
                }
            }
        }
        var off = best;
        while (findNextFrame(si, self.file, off)) |cand| {
            const hdr = parseFrameHeader(si, self.file[cand..]) catch break;
            const first = hdr.firstSample(si);
            if (first > target) break;
            if (first >= best_first) {
                best = cand;
                best_first = first;
            }
            off = cand + hdr.header_len;
        }
        self.pos = best;
        self.block_size = 0;
        self.block_pos = 0;
        self.samples_out = best_first;
        self.finished = false;
        self.md5_valid = false;
        while (self.samples_out < target) {
            if (!try self.nextBlock()) return FlacError.SeekOutOfRange;
            const skip: u32 = @intCast(@min(self.block_size, target - self.samples_out));
            self.block_pos = skip;
            self.samples_out += skip;
        }
    }

    /// STREAMINFO MD5 verdict; meaningful once `isFinished()` is true.
    pub fn md5Status(self: *const Decoder) Md5Status {
        if (!self.md5_valid or !self.finished) return .unchecked;
        if (!self.info.stream.hasMd5()) return .no_reference;
        var h = self.md5;
        var digest: [16]u8 = undefined;
        h.final(&digest);
        return if (std.mem.eql(u8, &digest, &self.info.stream.md5)) .match else .mismatch;
    }
};

test "crc8 and crc16 match the FLAC check vectors" {
    try std.testing.expectEqual(@as(u8, 0xF4), crc8("123456789"));
    try std.testing.expectEqual(@as(u16, 0xFEE8), crc16("123456789"));
    try std.testing.expectEqual(@as(u8, 0), crc8(""));
    try std.testing.expectEqual(@as(u16, 0), crc16(""));
}

const max_test_block: usize = 1152;

const TestWriter = struct {
    buf: []u8,
    bit: usize = 0,

    fn put(self: *TestWriter, value: u64, n: u7) void {
        var i: u7 = n;
        while (i > 0) {
            i -= 1;
            const byte = self.bit >> 3;
            const off: u3 = @intCast(self.bit & 7);
            if (off == 0) self.buf[byte] = 0;
            if (((value >> @intCast(i)) & 1) != 0) self.buf[byte] |= @as(u8, 0x80) >> off;
            self.bit += 1;
        }
    }

    fn putSigned(self: *TestWriter, v: i64, n: u7) void {
        const mask = (@as(u64, 1) << @intCast(n)) - 1;
        self.put(@as(u64, @bitCast(v)) & mask, n);
    }

    fn putUnary(self: *TestWriter, q: u64) void {
        var i: u64 = 0;
        while (i < q) : (i += 1) self.put(0, 1);
        self.put(1, 1);
    }

    fn putRice(self: *TestWriter, v: i32, k: u7) void {
        const u: u32 = (@as(u32, @bitCast(v)) << 1) ^ @as(u32, @bitCast(v >> 31));
        self.putUnary(u >> @intCast(k));
        self.put(u & ((@as(u64, 1) << @intCast(k)) - 1), k);
    }

    fn putLe32(self: *TestWriter, v: usize) void {
        for (0..4) |i| self.put((v >> @intCast(8 * i)) & 0xFF, 8);
    }

    fn alignByte(self: *TestWriter) void {
        while ((self.bit & 7) != 0) self.put(0, 1);
    }

    fn len(self: *const TestWriter) usize {
        return self.bit >> 3;
    }
};

const SubKind = enum { constant, verbatim, fixed, lpc };

const TestSub = struct {
    kind: SubKind = .verbatim,
    order: u8 = 0,
    coefs: []const i32 = &.{},
    precision: u8 = 12,
    shift: u8 = 0,
    wasted: u8 = 0,
    rice2: bool = false,
    part_order: u4 = 0,
    escape_part0: bool = false,
};

const TestFrame = struct {
    number: u64 = 0,
    variable: bool = false,
    assignment: ChannelAssignment = .independent,
    channels: u8 = 1,
    bits: u8 = 16,
    sample_rate_hz: u32 = 44_100,
    rate_from_si: bool = false,
    bits_from_si: bool = false,
    subs: [2]TestSub = .{ .{}, .{} },
};

fn testStreamInfo(channels: u8, bits: u8, rate: u32, max_bs: u16) StreamInfo {
    return .{
        .min_block_size = 16,
        .max_block_size = max_bs,
        .min_frame_size = 0,
        .max_frame_size = 0,
        .sample_rate_hz = rate,
        .channels = channels,
        .bits_per_sample = bits,
        .total_samples = 0,
        .md5 = @splat(0),
    };
}

fn genSignal(out: []i32, seed: u32, amp: i32, noise_mask: u32) void {
    var state = seed;
    for (out, 0..) |*s, i| {
        state = state *% 1103515245 +% 12345;
        const phase: i32 = @intCast(i % 128);
        const tri = (if (phase < 64) phase else 128 - phase) - 32;
        const noise = @as(i32, @intCast((state >> 16) & noise_mask)) - @as(i32, @intCast(noise_mask >> 1));
        s.* = tri * amp + noise;
    }
}

fn fixedPredict(s: []const i32, i: usize, order: usize) i64 {
    const a: i64 = if (order >= 1) s[i - 1] else 0;
    const b: i64 = if (order >= 2) s[i - 2] else 0;
    const c: i64 = if (order >= 3) s[i - 3] else 0;
    const d: i64 = if (order >= 4) s[i - 4] else 0;
    return switch (order) {
        0 => 0,
        1 => a,
        2 => 2 * a - b,
        3 => 3 * a - 3 * b + c,
        else => 4 * a - 6 * b + 4 * c - d,
    };
}

fn signedBits(v: i32) u7 {
    const m: u32 = @bitCast(if (v < 0) ~v else v);
    return @intCast(33 - @as(u32, @clz(m)));
}

fn encodeResidual(w: *TestWriter, res: []const i32, order: usize, sub: TestSub) void {
    const pbits: u7 = if (sub.rice2) 5 else 4;
    const max_k: u7 = if (sub.rice2) 30 else 14;
    w.put(@intFromBool(sub.rice2), 2);
    w.put(sub.part_order, 4);
    const part_len = res.len >> sub.part_order;
    var idx = order;
    for (0..(@as(usize, 1) << sub.part_order)) |p| {
        const chunk = res[idx .. (p + 1) * part_len];
        if (sub.escape_part0 and p == 0) {
            w.put(if (sub.rice2) 31 else 15, pbits);
            var nbits: u7 = 0;
            for (chunk) |v| nbits = @max(nbits, signedBits(v));
            w.put(nbits, 5);
            if (nbits > 0) {
                for (chunk) |v| w.putSigned(v, nbits);
            }
        } else {
            var sum: u64 = 0;
            for (chunk) |v| sum += @as(u64, @abs(v)) * 2;
            var k: u7 = 0;
            while (k < max_k and (@as(u64, chunk.len) << @intCast(k + 1)) <= sum) k += 1;
            w.put(k, pbits);
            for (chunk) |v| w.putRice(v, k);
        }
        idx = (p + 1) * part_len;
    }
}

fn encodeSubframe(w: *TestWriter, samples: []const i32, bits: u8, sub: TestSub) void {
    const n = samples.len;
    w.put(0, 1);
    w.put(switch (sub.kind) {
        .constant => 0,
        .verbatim => 1,
        .fixed => 8 + @as(u64, sub.order),
        .lpc => 31 + @as(u64, sub.order),
    }, 6);
    if (sub.wasted > 0) {
        w.put(1, 1);
        w.putUnary(sub.wasted - 1);
    } else w.put(0, 1);
    const eb: u7 = @intCast(bits - sub.wasted);
    var s: [max_test_block]i32 = undefined;
    for (samples, 0..) |v, i| s[i] = v >> @intCast(sub.wasted);
    var res: [max_test_block]i32 = undefined;
    switch (sub.kind) {
        .constant => return w.putSigned(s[0], eb),
        .verbatim => {
            for (s[0..n]) |v| w.putSigned(v, eb);
            return;
        },
        .fixed => {
            for (s[0..sub.order]) |v| w.putSigned(v, eb);
            for (sub.order..n) |i| res[i] = @intCast(s[i] - fixedPredict(s[0..n], i, sub.order));
        },
        .lpc => {
            for (s[0..sub.order]) |v| w.putSigned(v, eb);
            w.put(sub.precision - 1, 4);
            w.put(sub.shift, 5);
            for (sub.coefs) |q| w.putSigned(q, @intCast(sub.precision));
            for (sub.order..n) |i| {
                var sum: i64 = 0;
                for (sub.coefs, 1..) |q, j| sum += @as(i64, q) * s[i - j];
                res[i] = @intCast(s[i] - (sum >> @intCast(sub.shift)));
            }
        },
    }
    encodeResidual(w, res[0..n], sub.order, sub);
}

fn putCodedNumber(w: *TestWriter, v: u64) void {
    if (v < 0x80) return w.put(v, 8);
    var k: u7 = 2;
    while ((v >> @intCast(5 * k + 1)) != 0) k += 1;
    const lead: u64 = (@as(u64, 0xFF00) >> @intCast(k)) & 0xFF;
    w.put(lead | (v >> @intCast(6 * (k - 1))), 8);
    var i: u7 = k - 1;
    while (i > 0) {
        i -= 1;
        w.put(0x80 | ((v >> @intCast(6 * i)) & 0x3F), 8);
    }
}

fn encodeFrame(out: []u8, f: TestFrame, left: []const i32, right: []const i32) usize {
    const n = left.len;
    var w: TestWriter = .{ .buf = out };
    w.put(0x3FFE, 14);
    w.put(0, 1);
    w.put(@intFromBool(f.variable), 1);
    var bs_code: u64 = if (n <= 256) 6 else 7;
    for (0..4) |k| {
        if (n == @as(usize, 576) << @intCast(k)) bs_code = 2 + k;
    }
    for (0..8) |k| {
        if (n == @as(usize, 256) << @intCast(k)) bs_code = 8 + k;
    }
    if (n == 192) bs_code = 1;
    const rates = [_]u32{ 0, 88_200, 176_400, 192_000, 8_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 96_000 };
    var sr_code: u64 = 0;
    if (!f.rate_from_si) {
        sr_code = if (f.sample_rate_hz % 1000 == 0 and f.sample_rate_hz / 1000 <= 255) 12 else if (f.sample_rate_hz <= 65535) 13 else 14;
        for (rates, 0..) |r, i| {
            if (i > 0 and r == f.sample_rate_hz) sr_code = i;
        }
    }
    const ss_code: u64 = if (f.bits_from_si) 0 else switch (f.bits) {
        8 => 1,
        12 => 2,
        16 => 4,
        20 => 5,
        24 => 6,
        else => 7,
    };
    const ch_code: u64 = switch (f.assignment) {
        .independent => f.channels - 1,
        .left_side => 8,
        .right_side => 9,
        .mid_side => 10,
    };
    w.put(bs_code, 4);
    w.put(sr_code, 4);
    w.put(ch_code, 4);
    w.put(ss_code, 3);
    w.put(0, 1);
    putCodedNumber(&w, f.number);
    if (bs_code == 6) w.put(n - 1, 8);
    if (bs_code == 7) w.put(n - 1, 16);
    switch (sr_code) {
        12 => w.put(f.sample_rate_hz / 1000, 8),
        13 => w.put(f.sample_rate_hz, 16),
        14 => w.put(f.sample_rate_hz / 10, 16),
        else => {},
    }
    w.put(crc8(out[0..w.len()]), 8);
    const stereo = f.assignment != .independent or f.channels == 2;
    var a: [max_test_block]i32 = undefined;
    var b: [max_test_block]i32 = undefined;
    for (0..n) |i| {
        const l = left[i];
        const r = if (stereo) right[i] else 0;
        a[i] = switch (f.assignment) {
            .independent, .left_side => l,
            .right_side => l - r,
            .mid_side => (l + r) >> 1,
        };
        b[i] = if (f.assignment == .independent) r else if (f.assignment == .right_side) r else l - r;
    }
    const side0 = f.assignment == .right_side;
    const side1 = f.assignment == .left_side or f.assignment == .mid_side;
    encodeSubframe(&w, a[0..n], f.bits + @intFromBool(side0), f.subs[0]);
    if (stereo) encodeSubframe(&w, b[0..n], f.bits + @intFromBool(side1), f.subs[1]);
    w.alignByte();
    w.put(crc16(out[0..w.len()]), 16);
    return w.len();
}

fn writeStreamHeader(out: []u8, si: StreamInfo, tags: []const []const u8) usize {
    @memcpy(out[0..4], stream_marker);
    var w: TestWriter = .{ .buf = out, .bit = 32 };
    w.put(0, 8);
    w.put(34, 24);
    w.put(si.min_block_size, 16);
    w.put(si.max_block_size, 16);
    w.put(si.min_frame_size, 24);
    w.put(si.max_frame_size, 24);
    w.put(si.sample_rate_hz, 20);
    w.put(si.channels - 1, 3);
    w.put(si.bits_per_sample - 1, 5);
    w.put(si.total_samples, 36);
    for (si.md5) |b| w.put(b, 8);
    w.put(2, 8);
    w.put(4, 24);
    for ("TEST") |c| w.put(c, 8);
    if (tags.len > 0) {
        const vendor = "ra8-test";
        var body_len: usize = 8 + vendor.len;
        for (tags) |t| body_len += 4 + t.len;
        w.put(4, 8);
        w.put(body_len, 24);
        w.putLe32(vendor.len);
        for (vendor) |c| w.put(c, 8);
        w.putLe32(tags.len);
        for (tags) |t| {
            w.putLe32(t.len);
            for (t) |c| w.put(c, 8);
        }
    }
    w.put(0x81, 8);
    w.put(3, 24);
    w.put(0, 24);
    return w.len();
}

fn pcmMd5(left: []const i32, right: []const i32, channels: u8, bits: u8) [16]u8 {
    var h = std.crypto.hash.Md5.init(.{});
    const bytes_per: usize = (@as(usize, bits) + 7) / 8;
    for (left, 0..) |l, i| {
        for (0..channels) |c| {
            const s: u32 = @bitCast(if (c == 0) l else right[i]);
            for (0..bytes_per) |b| h.update(&[_]u8{@truncate(s >> @intCast(8 * b))});
        }
    }
    var d: [16]u8 = undefined;
    h.final(&d);
    return d;
}

test "parseFlacHeader parses STREAMINFO behind ID3v2, skips metadata and extracts VORBIS_COMMENT" {
    var buf: [512]u8 = undefined;
    const id3 = [_]u8{ 'I', 'D', '3', 4, 0, 0, 0, 0, 0, 6, 1, 2, 3, 4, 5, 6 };
    @memcpy(buf[0..id3.len], &id3);
    var si = testStreamInfo(2, 24, 192_000, 4608);
    si.min_block_size = 4608;
    si.min_frame_size = 14;
    si.max_frame_size = 0xABCDEF;
    si.total_samples = (1 << 35) + 12345;
    for (&si.md5, 0..) |*b, i| b.* = @intCast(i * 7 + 1);
    const long_artist: [70]u8 = @splat('A');
    const tags = [_][]const u8{ "title=Hi-Res Night Drive", "ARTIST=" ++ long_artist, "Album=Lossless", "TITLE=dup", "noequals" };
    const len = id3.len + writeStreamHeader(buf[id3.len..], si, &tags);
    try std.testing.expect(isFlac(buf[0..len]));

    const info = try parseFlacHeader(buf[0..len]);
    try std.testing.expectEqual(si, info.stream);
    try std.testing.expectEqual(len, info.audio_offset);
    try std.testing.expect(info.has_vorbis_comment);
    try std.testing.expectEqualStrings("Hi-Res Night Drive", info.title.slice());
    try std.testing.expectEqualStrings(long_artist[0..max_tag_len], info.artist.slice());
    try std.testing.expectEqualStrings("Lossless", info.album.slice());
    try std.testing.expectEqual(info.stream.total_samples, info.frameCount());
    try std.testing.expectEqual(@as(u32, 178_957_034), info.durationMs());
    try std.testing.expectEqual(@as(usize, 2 * 4608), requiredPlanarLen(&info));

    var tag: TagText = .{};
    tag.set("Caf\xc3\xa9\tX");
    try std.testing.expectEqualStrings("Caf\xc3\xa9 X", tag.slice());
    const xs: [63]u8 = @splat('x');
    tag.set(xs ++ "\xc3\xa9");
    try std.testing.expectEqual(@as(u8, 63), tag.len);

    // Malformed VORBIS_COMMENT never blocks playback.
    const plain = writeStreamHeader(&buf, testStreamInfo(1, 16, 44_100, 256), &.{});
    const plain_info = try parseFlacHeader(buf[0..plain]);
    try std.testing.expect(!plain_info.has_vorbis_comment);
    try std.testing.expectEqual(@as(u8, 0), plain_info.title.len);
}

test "decodeFrame decodes 16-bit mono CONSTANT, VERBATIM and FIXED order 0..4 bit-exact" {
    const si = testStreamInfo(1, 16, 44_100, 256);
    var pcm: [256]i32 = undefined;
    genSignal(&pcm, 7, 900, 0xFF);
    var buf: [4096]u8 = undefined;
    var planar: [256]i32 = undefined;

    const flat: [256]i32 = @splat(-1234);
    var len = encodeFrame(&buf, .{ .subs = .{ .{ .kind = .constant }, .{} } }, &flat, &flat);
    var fr = try decodeFrame(&si, buf[0..len], &planar);
    try std.testing.expectEqual(len, fr.frame_len);
    try std.testing.expectEqualSlices(i32, &flat, &planar);
    try std.testing.expectEqual(@as(u32, 256), fr.header.block_size);
    try std.testing.expectEqual(ChannelAssignment.independent, fr.header.assignment);

    len = encodeFrame(&buf, .{ .number = 5 }, &pcm, &pcm);
    fr = try decodeFrame(&si, buf[0..len], &planar);
    try std.testing.expectEqualSlices(i32, &pcm, &planar);
    try std.testing.expectEqual(@as(u64, 5), fr.header.coded_number);
    try std.testing.expectEqual(@as(u64, 5 * 256), fr.header.firstSample(&si));

    for (0..5) |order| {
        @memset(&planar, 0);
        const sub: TestSub = .{ .kind = .fixed, .order = @intCast(order), .part_order = @intCast(order % 3) };
        len = encodeFrame(&buf, .{ .number = 200 + order, .subs = .{ sub, .{} } }, &pcm, &pcm);
        fr = try decodeFrame(&si, buf[0..len], &planar);
        try std.testing.expectEqual(len, fr.frame_len);
        try std.testing.expectEqualSlices(i32, &pcm, &planar);
    }
}

test "decodeFrame decodes 24-bit LPC order 4 stereo in all channel modes with Rice2 and escapes" {
    const si = testStreamInfo(2, 24, 96_000, 1152);
    var left: [1152]i32 = undefined;
    var right: [1152]i32 = undefined;
    genSignal(&left, 11, 250_000, 0xFFFF);
    genSignal(&right, 12, 3, 0x3FF);
    for (&right, left) |*r, l| r.* += l >> 1;
    var buf: [16384]u8 = undefined;
    var planar: [2 * 1152]i32 = undefined;
    const coefs = [_]i32{ 1843, -1229, 512, -102 };
    const lpc: TestSub = .{ .kind = .lpc, .order = 4, .coefs = &coefs, .precision = 12, .shift = 10, .rice2 = true, .part_order = 2 };
    var lpc_esc = lpc;
    lpc_esc.escape_part0 = true;
    lpc_esc.part_order = 3;
    const modes = [_]ChannelAssignment{ .independent, .left_side, .right_side, .mid_side };
    for (modes, 0..) |mode, i| {
        @memset(&planar, 0);
        const f: TestFrame = .{ .number = i, .assignment = mode, .channels = 2, .bits = 24, .sample_rate_hz = 96_000, .subs = .{ lpc, lpc_esc } };
        const len = encodeFrame(&buf, f, &left, &right);
        const fr = try decodeFrame(&si, buf[0..len], &planar);
        try std.testing.expectEqual(mode, fr.header.assignment);
        try std.testing.expectEqual(@as(u8, 24), fr.header.bits_per_sample);
        try std.testing.expectEqualSlices(i32, &left, planar[0..1152]);
        try std.testing.expectEqualSlices(i32, &right, planar[1152..]);
    }
    // FIXED order 3 on the 25-bit side channel plus a VERBATIM mid channel.
    const f: TestFrame = .{ .assignment = .mid_side, .channels = 2, .bits = 24, .sample_rate_hz = 96_000, .subs = .{ .{}, .{ .kind = .fixed, .order = 3, .rice2 = true, .part_order = 4 } } };
    const len = encodeFrame(&buf, f, &left, &right);
    _ = try decodeFrame(&si, buf[0..len], &planar);
    try std.testing.expectEqualSlices(i32, &left, planar[0..1152]);
    try std.testing.expectEqualSlices(i32, &right, planar[1152..]);
}

test "decodeFrame handles wasted bits, odd block sizes, explicit rate codes and 36-bit sample numbers" {
    var pcm: [300]i32 = undefined;
    genSignal(&pcm, 3, 800, 0x7F);
    for (&pcm) |*s| s.* = (s.* >> 3) << 3;
    var buf: [4096]u8 = undefined;
    var planar: [300]i32 = undefined;
    const Case = struct { n: usize, rate: u32, wasted: u8, kind: SubKind, number: u64, variable: bool };
    const cases = [_]Case{
        .{ .n = 100, .rate = 22_050, .wasted = 3, .kind = .fixed, .number = 0, .variable = false },
        .{ .n = 300, .rate = 44_000, .wasted = 2, .kind = .verbatim, .number = (1 << 31) - 1, .variable = false },
        .{ .n = 192, .rate = 11_025, .wasted = 1, .kind = .constant, .number = (1 << 36) - 1, .variable = true },
        .{ .n = 17, .rate = 100_010, .wasted = 0, .kind = .fixed, .number = 1 << 20, .variable = true },
        .{ .n = 288, .rate = 8_000, .wasted = 3, .kind = .lpc, .number = 300, .variable = true },
    };
    const coefs = [_]i32{ 3, -2, 1 };
    for (cases) |c| {
        const si = testStreamInfo(1, 16, c.rate, 300);
        const sub: TestSub = .{ .kind = c.kind, .order = if (c.kind == .lpc) 3 else if (c.kind == .fixed) 2 else 0, .coefs = &coefs, .precision = 4, .shift = 1, .wasted = c.wasted };
        const src = pcm[0..c.n];
        var expect: [300]i32 = undefined;
        @memcpy(expect[0..c.n], src);
        if (c.kind == .constant) @memset(expect[0..c.n], src[0]);
        const len = encodeFrame(&buf, .{ .number = c.number, .variable = c.variable, .sample_rate_hz = c.rate, .subs = .{ sub, .{} } }, expect[0..c.n], expect[0..c.n]);
        const fr = try decodeFrame(&si, buf[0..len], &planar);
        try std.testing.expectEqual(@as(u32, @intCast(c.n)), fr.header.block_size);
        try std.testing.expectEqual(c.rate, fr.header.sample_rate_hz);
        try std.testing.expectEqual(c.number, fr.header.coded_number);
        try std.testing.expectEqual(c.variable, fr.header.variable_blocksize);
        try std.testing.expectEqualSlices(i32, expect[0..c.n], planar[0..c.n]);
    }
    // Sample rate and bit depth inherited from STREAMINFO (codes 0).
    const si = testStreamInfo(1, 16, 352_800, 300);
    const len = encodeFrame(&buf, .{ .rate_from_si = true, .bits_from_si = true, .subs = .{ .{ .kind = .fixed, .order = 4, .part_order = 2 }, .{} } }, pcm[0..256], pcm[0..256]);
    const fr = try decodeFrame(&si, buf[0..len], &planar);
    try std.testing.expectEqual(@as(u32, 352_800), fr.header.sample_rate_hz);
    try std.testing.expectEqualSlices(i32, pcm[0..256], planar[0..256]);
}

fn buildTestStream(
    out: []u8,
    si: StreamInfo,
    tags: []const []const u8,
    sizes: []const usize,
    variable: bool,
    left: []const i32,
    right: []const i32,
    template: TestFrame,
) usize {
    var len = writeStreamHeader(out, si, tags);
    var first: usize = 0;
    for (sizes, 0..) |n, i| {
        var f = template;
        f.variable = variable;
        f.number = if (variable) first else i;
        len += encodeFrame(out[len..], f, left[first .. first + n], right[first .. first + n]);
        first += n;
    }
    return len;
}

test "Decoder streams 24-bit stereo to left-justified PcmFrameI32 and ring words with MD5 match" {
    var left: [1000]i32 = undefined;
    var right: [1000]i32 = undefined;
    genSignal(&left, 21, 200_000, 0xFFF);
    genSignal(&right, 22, -150_000, 0xFFF);
    var si = testStreamInfo(2, 24, 192_000, 384);
    si.min_block_size = 384;
    si.total_samples = 1000;
    si.md5 = pcmMd5(&left, &right, 2, 24);
    const coefs = [_]i32{ 2, -1 };
    const tmpl: TestFrame = .{ .assignment = .left_side, .channels = 2, .bits = 24, .sample_rate_hz = 192_000, .subs = .{
        .{ .kind = .lpc, .order = 2, .coefs = &coefs, .precision = 3, .shift = 0, .part_order = 1 },
        .{ .kind = .fixed, .order = 2, .rice2 = true },
    } };
    var file: [16384]u8 = undefined;
    const sizes = [_]usize{ 384, 384, 232 };
    const len = buildTestStream(&file, si, &.{"TITLE=Hi-Res Test"}, &sizes, false, &left, &right, tmpl);

    var planar: [2 * 384]i32 = undefined;
    try std.testing.expectError(FlacError.BufferTooSmall, Decoder.init(file[0..len], planar[0..767], .{}));
    var dec = try Decoder.init(file[0..len], &planar, .{ .verify_md5 = true });
    try std.testing.expectEqualStrings("Hi-Res Test", dec.info.title.slice());
    var frames: [100]PcmFrameI32 = undefined;
    var total: usize = 0;
    while (true) {
        const got = try dec.readPcmFramesI32(&frames);
        if (got == 0) break;
        for (frames[0..got], total..) |f, i| {
            try std.testing.expectEqual(left[i] << 8, f.left);
            try std.testing.expectEqual(right[i] << 8, f.right);
        }
        total += got;
    }
    try std.testing.expectEqual(@as(usize, 1000), total);
    try std.testing.expect(dec.isFinished());
    try std.testing.expectEqual(@as(u32, 3), dec.frames_decoded);
    try std.testing.expectEqual(Md5Status.match, dec.md5Status());

    dec.rewind();
    var words: [154]u32 = undefined;
    total = 0;
    while (true) {
        const got = try dec.readPcmWords(&words);
        if (got == 0) break;
        try std.testing.expect(got % 2 == 0);
        for (0..got / 2) |i| {
            try std.testing.expectEqual(@as(u32, @bitCast(left[total + i] << 8)), words[2 * i]);
            try std.testing.expectEqual(@as(u32, @bitCast(right[total + i] << 8)), words[2 * i + 1]);
        }
        total += got / 2;
    }
    try std.testing.expectEqual(@as(usize, 1000), total);
    try std.testing.expectEqual(Md5Status.match, dec.md5Status());

    // A wrong STREAMINFO MD5 is reported as a mismatch.
    file[8 + 18] ^= 0x01;
    var bad = try Decoder.init(file[0..len], &planar, .{ .verify_md5 = true });
    while (try bad.readPcmFramesI32(&frames) != 0) {}
    try std.testing.expectEqual(Md5Status.mismatch, bad.md5Status());
}

test "Decoder seeks sample-accurately, duplicates mono and conceals a corrupt frame" {
    var pcm: [1000]i32 = undefined;
    genSignal(&pcm, 5, 700, 0x3F);
    var si = testStreamInfo(1, 16, 48_000, 300);
    si.total_samples = 1000;
    const tmpl: TestFrame = .{ .sample_rate_hz = 48_000, .subs = .{ .{ .kind = .fixed, .order = 1 }, .{} } };
    var file: [8192]u8 = undefined;
    const sizes = [_]usize{ 200, 300, 250, 250 };
    const len = buildTestStream(&file, si, &.{}, &sizes, true, &pcm, &pcm, tmpl);
    var planar: [300]i32 = undefined;
    var dec = try Decoder.init(file[0..len], &planar, .{ .verify_md5 = true });
    var frames: [4]PcmFrameI32 = undefined;

    for ([_]u64{ 517, 0, 200, 999, 499, 750 }) |target| {
        try dec.seekToSample(target);
        try std.testing.expectEqual(target, dec.samples_out);
        const got = try dec.readPcmFramesI32(&frames);
        const start: usize = @intCast(target);
        try std.testing.expectEqual(@min(@as(usize, 4), 1000 - start), got);
        for (frames[0..got], start..) |f, i| {
            try std.testing.expectEqual(pcm[i] << 16, f.left);
            try std.testing.expectEqual(f.left, f.right);
        }
    }
    try std.testing.expectError(FlacError.SeekOutOfRange, dec.seekToSample(1000));
    try std.testing.expectEqual(Md5Status.unchecked, dec.md5Status());

    // Corrupt a residual byte in frame 2 (samples 200..499).
    const info = try parseFlacHeader(file[0..len]);
    const f2 = findNextFrame(&info.stream, file[0..len], info.audio_offset + 1).?;
    file[f2 + 20] ^= 0x10;
    var strict = try Decoder.init(file[0..len], &planar, .{});
    var big: [1000]PcmFrameI32 = undefined;
    try std.testing.expectEqual(@as(usize, 200), try strict.readPcmFramesI32(&big));
    try std.testing.expectError(FlacError.BadFrameCrc, strict.readPcmFramesI32(&big));

    var conceal = try Decoder.init(file[0..len], &planar, .{ .conceal_errors = true, .verify_md5 = true });
    const got = try conceal.readPcmFramesI32(&big);
    try std.testing.expectEqual(@as(usize, 700), got);
    try std.testing.expectEqual(@as(u32, 1), conceal.corrupt_frames);
    try std.testing.expectEqual(@as(u64, 1000), conceal.samples_out);
    try std.testing.expectEqual(pcm[199] << 16, big[199].left);
    try std.testing.expectEqual(pcm[500] << 16, big[200].left);
    try std.testing.expectEqual(pcm[999] << 16, big[699].right);
    try std.testing.expectEqual(Md5Status.unchecked, conceal.md5Status());
}

test "parseFlacHeader and decodeFrame reject corrupt, truncated and unsupported streams" {
    var buf: [512]u8 = undefined;
    try std.testing.expectError(FlacError.TooShort, parseFlacHeader("fLa"));
    try std.testing.expectError(FlacError.InvalidMarker, parseFlacHeader("OggS\x00\x00\x00\x00"));
    try std.testing.expect(!isFlac("RIFF"));

    const good = testStreamInfo(2, 16, 44_100, 4096);
    var len = writeStreamHeader(&buf, good, &.{});
    for (0..len) |cut| try std.testing.expectError(FlacError.TooShort, parseFlacHeader(buf[0..cut]));
    buf[4] = 0x02;
    try std.testing.expectError(FlacError.MissingStreamInfo, parseFlacHeader(buf[0..len]));

    const Bad = struct { si: StreamInfo, err: FlacError };
    var six = good;
    six.channels = 6;
    var b32 = good;
    b32.bits_per_sample = 32;
    var b4 = good;
    b4.bits_per_sample = 4;
    var sr0 = good;
    sr0.sample_rate_hz = 0;
    var bs8 = good;
    bs8.max_block_size = 8;
    var bsx = good;
    bsx.min_block_size = 8192;
    const bads = [_]Bad{
        .{ .si = six, .err = FlacError.UnsupportedChannels },
        .{ .si = b32, .err = FlacError.UnsupportedBitDepth },
        .{ .si = b4, .err = FlacError.UnsupportedBitDepth },
        .{ .si = sr0, .err = FlacError.UnsupportedSampleRate },
        .{ .si = bs8, .err = FlacError.InvalidBlockSize },
        .{ .si = bsx, .err = FlacError.InvalidBlockSize },
    };
    for (bads) |b| {
        len = writeStreamHeader(&buf, b.si, &.{});
        try std.testing.expectError(b.err, parseFlacHeader(buf[0..len]));
    }
    len = writeStreamHeader(&buf, good, &.{});
    buf[len - 7] = 0xFF; // PADDING -> reserved type 127 (last)
    try std.testing.expectError(FlacError.InvalidMetadata, parseFlacHeader(buf[0..len]));

    const si = testStreamInfo(1, 16, 44_100, 256);
    var pcm: [256]i32 = undefined;
    genSignal(&pcm, 9, 500, 0xFF);
    var frame: [2048]u8 = undefined;
    var planar: [256]i32 = undefined;
    const flen = encodeFrame(&frame, .{ .number = 3 }, &pcm, &pcm);
    for (0..flen) |cut| {
        if (decodeFrame(&si, frame[0..cut], &planar)) |_| return error.TestUnexpectedResult else |_| {}
    }
    try std.testing.expectError(FlacError.Truncated, decodeFrame(&si, frame[0 .. flen - 1], &planar));
    try std.testing.expectError(FlacError.Truncated, decodeFrame(&si, frame[0..3], &planar));
    try std.testing.expectError(FlacError.BufferTooSmall, decodeFrame(&si, frame[0..flen], planar[0..255]));

    const Patch = struct { at: usize, xor: u8, err: FlacError };
    const patches = [_]Patch{
        .{ .at = 0, .xor = 0xFF, .err = FlacError.LostSync },
        .{ .at = 1, .xor = 0x02, .err = FlacError.LostSync },
        .{ .at = 4, .xor = 0x01, .err = FlacError.BadHeaderCrc },
        .{ .at = 3, .xor = 0x01, .err = FlacError.InvalidFrameHeader },
        .{ .at = 3, .xor = 0xB0, .err = FlacError.InvalidFrameHeader },
        .{ .at = 3, .xor = 0x0E, .err = FlacError.InvalidFrameHeader },
        .{ .at = 2, .xor = 0x80, .err = FlacError.InvalidFrameHeader },
        .{ .at = 2, .xor = 0x06, .err = FlacError.InvalidFrameHeader },
        .{ .at = 4, .xor = 0x80, .err = FlacError.InvalidFrameHeader },
        .{ .at = 3, .xor = 0x04, .err = FlacError.BadHeaderCrc },
        .{ .at = 6, .xor = 0x80, .err = FlacError.InvalidSubframe },
        .{ .at = 6, .xor = 0x06, .err = FlacError.InvalidSubframe },
        .{ .at = 40, .xor = 0x08, .err = FlacError.BadFrameCrc },
        .{ .at = flen - 1, .xor = 0x01, .err = FlacError.BadFrameCrc },
    };
    for (patches) |p| {
        var bad = frame;
        bad[p.at] ^= p.xor;
        try std.testing.expectError(p.err, decodeFrame(&si, bad[0..flen], &planar));
    }
    // Header bit depth / channel count disagreeing with STREAMINFO.
    const si24 = testStreamInfo(1, 24, 44_100, 256);
    try std.testing.expectError(FlacError.StreamInfoMismatch, decodeFrame(&si24, frame[0..flen], &planar));
    const si_st = testStreamInfo(2, 16, 44_100, 256);
    try std.testing.expectError(FlacError.StreamInfoMismatch, decodeFrame(&si_st, frame[0..flen], &planar));

    // Reserved residual coding method (FIXED order 0: method bits follow the subframe header).
    const rlen = encodeFrame(&frame, .{ .subs = .{ .{ .kind = .fixed, .order = 0 }, .{} } }, &pcm, &pcm);
    frame[7] |= 0x80;
    try std.testing.expectError(FlacError.InvalidResidual, decodeFrame(&si, frame[0..rlen], &planar));
    // Partition order that does not divide the block.
    frame[7] = (frame[7] & 0x03) | 0x3C;
    try std.testing.expectError(FlacError.InvalidResidual, decodeFrame(&si, frame[0..rlen], &planar));
}

fn genReference(left: []i32, right: []i32, hires: bool) void {
    var state: u32 = 12345;
    for (left, right, 0..) |*l, *r, n| {
        state = state *% 1103515245 +% 12345;
        const noise = @as(i32, @intCast((state >> 16) & 0x3F)) - 32;
        const saw = @as(i32, @intCast((n * 97) % 4096)) - 2048;
        var lv = saw * 8 + noise;
        var rv = -saw * 4 + (noise >> 1);
        if (hires) {
            lv = lv * 256 + @as(i32, @intCast((n * 5) & 0xFF));
            rv = rv * 256 - @as(i32, @intCast(n & 0x7F));
        }
        l.* = lv;
        r.* = rv;
    }
}

test "Decoder decodes ffmpeg-encoded 16-bit and 24-bit reference FLAC files bit-exact" {
    const Vec = struct { hex: []const u8, hires: bool, rate: u32, bits: u8, frames: u32 };
    const vecs = [_]Vec{
        .{ .hex = ffmpeg_s16_hex, .hires = false, .rate = 44_100, .bits = 16, .frames = 4 },
        .{ .hex = ffmpeg_s24_hex, .hires = true, .rate = 96_000, .bits = 24, .frames = 3 },
    };
    var left: [600]i32 = undefined;
    var right: [600]i32 = undefined;
    var file: [4096]u8 = undefined;
    var planar: [2 * 256]i32 = undefined;
    var frames: [600]PcmFrameI32 = undefined;
    for (vecs) |v| {
        genReference(&left, &right, v.hires);
        const bytes = try std.fmt.hexToBytes(&file, v.hex);
        var dec = try Decoder.init(bytes, &planar, .{ .verify_md5 = true });
        try std.testing.expectEqual(v.rate, dec.info.stream.sample_rate_hz);
        try std.testing.expectEqual(v.bits, dec.info.stream.bits_per_sample);
        try std.testing.expectEqual(@as(u8, 2), dec.info.stream.channels);
        try std.testing.expectEqual(@as(u64, 600), dec.info.frameCount());
        try std.testing.expectEqualStrings("Saw Test", dec.info.title.slice());
        try std.testing.expectEqualStrings("RA8 DAP", dec.info.artist.slice());
        const got = try dec.readPcmFramesI32(&frames);
        try std.testing.expectEqual(@as(usize, 600), got);
        try std.testing.expectEqual(@as(usize, 0), try dec.readPcmFramesI32(&frames));
        const shift: u5 = @intCast(32 - @as(u32, v.bits));
        for (frames[0..got], left, right) |f, l, r| {
            try std.testing.expectEqual(l, f.left >> shift);
            try std.testing.expectEqual(r, f.right >> shift);
        }
        try std.testing.expectEqual(v.frames, dec.frames_decoded);
        try std.testing.expectEqual(Md5Status.match, dec.md5Status());
    }
}

fn encodeStereo32Frame(
    out: []u8,
    assignment: ChannelAssignment,
    left: []const i32,
    right: []const i32,
    wasted_side: u8,
    sub_kind: SubKind,
) usize {
    const n = left.len;
    var w: TestWriter = .{ .buf = out };
    w.put(0x3FFE, 14);
    w.put(0, 1);
    w.put(0, 1);
    w.put(6, 4); // 8-bit block size - 1
    w.put(10, 4); // 48 kHz
    const ch_code: u64 = switch (assignment) {
        .independent => 1,
        .left_side => 8,
        .right_side => 9,
        .mid_side => 10,
    };
    w.put(ch_code, 4);
    w.put(7, 3); // ss_code == 7 -> 32-bit PCM
    w.put(0, 1);
    w.put(0, 8); // frame number 0
    w.put(n - 1, 8);
    w.put(crc8(out[0..w.len()]), 8);

    const writeSub64 = struct {
        fn call(tw: *TestWriter, vals: []const i64, sub_bits: u8, wasted: u8, kind: SubKind) void {
            tw.put(0, 1);
            tw.put(switch (kind) {
                .constant => 0,
                .verbatim => 1,
                .fixed => 9, // FIXED order 1
                .lpc => 32, // LPC order 1
            }, 6);
            if (wasted > 0) {
                tw.put(1, 1);
                tw.putUnary(wasted - 1);
            } else {
                tw.put(0, 1);
            }
            const eb: u7 = @intCast(sub_bits - wasted);
            const sh: u6 = @intCast(wasted);
            switch (kind) {
                .constant => tw.putSigned(vals[0] >> sh, eb),
                .verbatim => for (vals) |v| tw.putSigned(v >> sh, eb),
                .fixed => {
                    tw.putSigned(vals[0] >> sh, eb);
                    tw.put(1, 2); // Rice2
                    tw.put(0, 4); // part_order = 0
                    tw.put(31, 5); // escape partition
                    tw.put(31, 5); // 31-bit raw residuals
                    for (1..vals.len) |i| {
                        const diff = (vals[i] >> sh) - (vals[i - 1] >> sh);
                        tw.putSigned(diff, 31);
                    }
                },
                .lpc => {
                    tw.putSigned(vals[0] >> sh, eb);
                    tw.put(3, 4); // precision = 4 bits
                    tw.put(0, 5); // shift = 0
                    tw.putSigned(1, 4); // coef = 1 (s[i-1])
                    tw.put(1, 2); // Rice2
                    tw.put(0, 4); // part_order = 0
                    tw.put(31, 5); // escape partition
                    tw.put(31, 5); // 31-bit raw residuals
                    for (1..vals.len) |i| {
                        const diff = (vals[i] >> sh) - (vals[i - 1] >> sh);
                        tw.putSigned(diff, 31);
                    }
                },
            }
        }
    }.call;

    var ch0: [32]i64 = undefined;
    var ch1: [32]i64 = undefined;
    for (0..n) |i| {
        const l: i64 = left[i];
        const r: i64 = right[i];
        ch0[i] = switch (assignment) {
            .independent, .left_side => l,
            .right_side => l - r,
            .mid_side => (l + r) >> 1,
        };
        ch1[i] = switch (assignment) {
            .independent, .right_side => r,
            .left_side, .mid_side => l - r,
        };
    }
    const side0 = assignment == .right_side;
    const side1 = assignment == .left_side or assignment == .mid_side;
    writeSub64(&w, ch0[0..n], 32 + @as(u8, @intFromBool(side0)), if (side0) wasted_side else 0, sub_kind);
    writeSub64(&w, ch1[0..n], 32 + @as(u8, @intFromBool(side1)), if (side1) wasted_side else 0, sub_kind);
    w.alignByte();
    w.put(crc16(out[0..w.len()]), 16);
    return w.len();
}

test "decodeFrame handles 32-bit stereo (ss_code == 7) left_side/right_side/mid_side and rejects wasted == 32" {
    const si = testStreamInfo(2, 32, 48_000, 16);
    const max_i32 = std.math.maxInt(i32);
    const min_i32 = std.math.minInt(i32);
    const left = [_]i32{
        max_i32,       min_i32,        0,           -1,
        1_500_000_000, -1_234_567,     max_i32 - 7, min_i32 + 5,
        2_000_000_000, -2_000_000_000, 42,          -42,
        1_073_741_824, -1_073_741_824, 1,           -2,
    };
    const right = [_]i32{
        min_i32,        max_i32,       0,           0,
        -1_500_000_000, 1_234_567,     min_i32 + 3, max_i32 - 9,
        -1_999_999_999, 1_999_999_999, -42,         42,
        -1_073_741_824, 1_073_741_824, -1,          2,
    };
    var buf: [2048]u8 = undefined;
    var planar: [32]i32 = undefined;

    // 1. Full-scale 32-bit stereo VERBATIM across left_side, right_side, and mid_side (33-bit side!).
    for ([_]ChannelAssignment{ .left_side, .right_side, .mid_side }) |mode| {
        @memset(&planar, 0);
        const flen = encodeStereo32Frame(&buf, mode, &left, &right, 0, .verbatim);
        const fr = try decodeFrame(&si, buf[0..flen], &planar);
        try std.testing.expectEqual(@as(u8, 32), fr.header.bits_per_sample);
        try std.testing.expectEqual(mode, fr.header.assignment);
        try std.testing.expectEqualSlices(i32, &left, planar[0..16]);
        try std.testing.expectEqualSlices(i32, &right, planar[16..32]);
    }

    // 2. CONSTANT, FIXED, and LPC subframes on 32-bit stereo mid_side and left_side.
    const c_left: [16]i32 = @splat(max_i32);
    const c_right: [16]i32 = @splat(min_i32);
    for ([_]ChannelAssignment{ .left_side, .mid_side }) |mode| {
        const flen = encodeStereo32Frame(&buf, mode, &c_left, &c_right, 0, .constant);
        _ = try decodeFrame(&si, buf[0..flen], &planar);
        try std.testing.expectEqualSlices(i32, &c_left, planar[0..16]);
        try std.testing.expectEqualSlices(i32, &c_right, planar[16..32]);
    }
    var smooth_l: [16]i32 = undefined;
    var smooth_r: [16]i32 = undefined;
    for (0..16) |i| {
        const off: i32 = @intCast(i * 1000);
        smooth_l[i] = max_i32 - 20_000 + off;
        smooth_r[i] = min_i32 + 20_000 - off;
    }
    for ([_]SubKind{ .fixed, .lpc }) |kind| {
        for ([_]ChannelAssignment{ .left_side, .mid_side }) |mode| {
            const flen = encodeStereo32Frame(&buf, mode, &smooth_l, &smooth_r, 0, kind);
            _ = try decodeFrame(&si, buf[0..flen], &planar);
            try std.testing.expectEqualSlices(i32, &smooth_l, planar[0..16]);
            try std.testing.expectEqualSlices(i32, &smooth_r, planar[16..32]);
        }
    }

    // 3. wasted == 31 on 33-bit side subframe decodes cleanly without panic.
    const w31_l: [16]i32 = @splat(min_i32);
    const w31_r: [16]i32 = @splat(0);
    const flen_w31 = encodeStereo32Frame(&buf, .mid_side, &w31_l, &w31_r, 31, .constant);
    _ = try decodeFrame(&si, buf[0..flen_w31], &planar);
    try std.testing.expectEqualSlices(i32, &w31_l, planar[0..16]);
    try std.testing.expectEqualSlices(i32, &w31_r, planar[16..32]);

    // 4. wasted == 32 on 33-bit side subframe returns InvalidSubframe cleanly (zero u5 cast panic!).
    const zero: [16]i32 = @splat(0);
    for ([_]ChannelAssignment{ .left_side, .mid_side }) |mode| {
        const flen_w32 = encodeStereo32Frame(&buf, mode, &zero, &zero, 32, .constant);
        try std.testing.expectError(FlacError.InvalidSubframe, decodeFrame(&si, buf[0..flen_w32], &planar));
    }
}

const ffmpeg_s16_hex =
    "664c61430000002200c000c000007400026d0ac442f000000258acb509f867747f1b5c1e67deae1274dd8400" ++
    "00320600000066666d706567020000000e0000007469746c653d53617720546573740e000000617274697374" ++
    "3d52413820444150fff819a800a240effde73763120f69692ae4e5e37659357519f2f55d0fab6775add8c853" ++
    "1b44c0a01413f17eca1949298588d61903d0774400441788591d9b1a119d5ae5b0c0283ea36a8e90e82dc619" ++
    "da27cbd69bb74d63292799b51ceeb214a825cd93f0f213e38457848ab6776eee1ef901104115121125943138" ++
    "16429608000c6faff37e71c1b71ee5d45abb35e7bba2ff776a303b13088288c43185a4f9c8011026e524b39a" ++
    "0348684f11ee1145e1764963767869c6856b900a31a99ab7a1ba55714a3a4ef2e5f2e167e8f0c144a522b5a4" ++
    "4f3fc9d3ace1102250540c41c8ae5dbdbd2798fa9f511c91192c13a13414e29640000c73bf748e6bc43826d4" ++
    "d9ba8f4068abae507ab3b95069c732d8ac388f240cfff739baf096472bdcdca6d275eaaae52ea837ef1dbbc9" ++
    "7ae9b84e72c7ab4db21081479ac1e68a14622cdb4722bc05f2240f91704bb13dc55a16725ed98e4de84bb5cf" ++
    "293ddcfb710292174003d2dbf2eec5b5aec31a373966494ae8ebda9cbda748cf581157b405df168171d7c022" ++
    "013dcb346203651e00fd625c312504f414ea58d977a62699e06c51c387681e982049a84d000f61f02fbb86dc" ++
    "9b1c6b2ba85e8a59e7e62f94aebe7eadaff0468b64eefc918c14e704502d966b6b829d40f467ee90f8497137" ++
    "852315f85c8186ade613ae0ef7bd4cfa4bf8c41d4007b83828dea36e8d9c3475533593fdf1da0d5750e767dc" ++
    "18cf29b135d8c6306ee7652031310a925ea3419c70f7222db12124c0148e56796dc5fd197469b1bcc7419e12" ++
    "7db3505f001f03e1ab7badc8f67ed7ab53fd2bb407cd8f2e0d235f31bef2ee4f582e08898a88d54fcc504014" ++
    "3cfff819a801a5400177e737281250b7cca314b2c45f8d298f3de72447578919018b9a099d9b2daddb300285" ++
    "6a16a5e9b5c22c7b88936ce170b3da7c37f0965154db211d8549606a09010a274620cd56fae69cb3db7d4fd0" ++
    "82091c95c9d49a8a494b40b040005e9e079771de51bbb6eed4d23a36eeb5ea0e0ebf6b9b899ce4308434f35f" ++
    "9794a51172ac5a4cf19b3887d8fd2f00318323b2c33d35536235a8051fd54d5fd2bc14120eccaf6b4a4bdde7" ++
    "e4e370f84c4bb8184509144c9a6719de3005e0ad4af6648c89ca37a7d848c4605205c053469d4a9cb6000063" ++
    "5e3ba1f36e6bb7f71ee0d47ab6e41ac7d7b6166a2be1e4c0240da9e8388ff12e25e4e0b597831e724ee9d15e" ++
    "0a62e64266467166d6b26bc6d900a1baafa9340047d739b94099bb2e5678f3ebc84e23c09982860ae92d74c2" ++
    "56f2ddd597775ea47cadff220e6444800791381bde436f4d091675f2fc92ede858b5417f4e7fa930029e5d39" ++
    "5e96927127c922e9410b746433709e2841f6233c97127f8ab92d4cbe93214d3e375ce7b3c04fac6a0c643a40" ++
    "0795b865de7b704d9f75c6d4bb497cf73349c9ac90cad5d9663c611e3582be3ea1a3052599bed8b7063b81e9" ++
    "840291424aa13be54596745e6378bee87bb58f23bdd8fcd903c2182003d27c33efc1b97685313f59a0caa242" ++
    "76df58f467e436d647c92b9d6b56c4ade8ee840b2619570be66b83a21f25888d24a89b929b8af42ea0c56337" ++
    "8d8c38dceae3de5a80410b8001eb0e2bb7eddd5b6c6d7f7571d387428ce8727d2526d3d16d93356fcb88950d" ++
    "4054c3f2cca1693b771d18f1b7d810c247c132e52695d25b83784ae663ad0f073d4af98bfde4210893800f1c" ++
    "f037bc1c8dd5fff819a802ac40f2f0e7377411c728b316258962bd7da76466e6e265c6b97110e631407a9b62" ++
    "045c0d04aa0610c198e39675cff1fe13a13816019352662ca2cc00019df33e85cab6bf0bd53abb535de6df55" ++
    "dbd5c75b63291c84b1553c6735f27f08c14528a5fcc598d38074577b989583d91d905a55a0daada9c0295ea7" ++
    "e93e09792b745d355d19ffa2769aedd66d122be57bf880254b72bc428883c85a25602fa568da1a838c218204" ++
    "2082602c62aca50655e56e000341e71d7f8b712dedb474feb4bbe4a744f2ddd4cf642a1b0c2372718dfbda45" ++
    "1f92804b4b716b36a64ce4aef2afa31b315b1c33e34134cb4c80531d3ed44c17525ade90750d6ffea0fd9a5e" ++
    "5e4d11dc45838dd442934651c620c430ae206c7db9cdde44a3d299c4ab6fe6dbaafe923d06e9cc38a1732961" ++
    "97d1a65cf5fbc8c25232cd98fcdda786620448bd25189d82a28b1c2f00c4933ecd8438a0ed46fcfc80610970" ++
    "01ee3deeb73bda835e0d5e34add09f397c9f095fb8944f87c5dad27a79461823e1b05a2d93a0b1861b35c1d8" ++
    "4fd224d8a582db8cc837c3772ce22397ceb7bbe8f5abe68fec105f001ef8dfb7747d0ad22299c04bde48b74d" ++
    "627521f3b9febec0aaa1d97bb026e2f83901188ad46f2102850019b33f7087b23b09b228d0ad12e2cc0e3260" ++
    "d3f37b0e6d6fc51fbb2096003e4dbfeef19b69ec8bad4ea0fa2de7c191309b6bf1587caceb667fcd40a10e28" ++
    "6097fd49425492f71990e3c79c11444d8164c6071ad1bb526f95c9a7475db07999ef57e3480c800f9e703fbc" ++
    "ce86131344ee268f27c9005a8d65d18f78e118fb51a2f56e243a55868e7be2891920f0824f0bcc2c8afff869" ++
    "a803170f4604680551061606b0e73d82fe1bf9f3b70015ef90492593114215c1791781a01b69b71e00000832" ++
    "ae89e5f513b525521fdba306bc43f2c2425144b739ec47ea9fe13dab80dda3388ceabbc92fa2904a22a848e0" ++
    "9a894522a6e59480062a286bbbbadfe3debefa7a15df148357";
const ffmpeg_s24_hex =
    "664c614300000022010001000001f200051917700370000002588597ecfd3bb10e89b83d799b02c0c4128400" ++
    "00320600000066666d706567020000000e0000007469746c653d53617720546573740e000000617274697374" ++
    "3d52413820444150fff88bac008957f7fe80f0ad03e30f0bc9361f98384f3d38be9131bd5263fb05c8f6d593" ++
    "ef3a2be1485f39d687fd9005dfe4ffe87f7900680017fc20022fe3ffb954713c95ddd59ae778ebe8d5e65565" ++
    "4c2071b74a2e93bfa8bf5113e00a7b8785d3d369eeac46771adc45c774791a4e1033a6deed433c5c4fb11909" ++
    "152279c42e84976d932d30001b27ec21590798c72090ede3553c5f4d77b11e438ce7849c1402591215738994" ++
    "f4e8a9787aebc99c31b0342890187f2d4f667c4b98a8869a764793c7844631616e58609874e6a1a1ae7873f5" ++
    "1e6728fdea08aea1099b26d0c4c5a00006f5c70483c1895108443bb513d043fa71f22465311ba446ca8e86aa" ++
    "4b7d7ac7f153bb7ec38c4699a968290a2a8a37449b42a4e1b608f92831d846f516c4c434b46d2eb34978e28d" ++
    "394f6eeb5bbbdafbc13dab0439208ffd913ba25e360003753f6d689c3e968d507ee1117d3a88824384cf8425" ++
    "c9a84685e3e2b2a97331f8f8df44cb06099e755cd59a909b8846942b7298088d368770911f9860de145087e3" ++
    "61e5411e459b90d4f8213c818ff6a90be620bc6481949b198000deb5e283980aae241e84fca06a48348db9af" ++
    "3e6a44209e539a10b6946dca7646a18cc64603d48814c51306081684c410bfba6e1b33825f1a8f92a210b491" ++
    "5d29228982732578b41737b00e0673b5c8e3bc11cb68a0eaa4c5889309130630001bbeac45c902144615114e" ++
    "c431a10638477e11c07475c929034436ee7537664d4559de3782ce83f776cb8c8b374bea843223e191bbc845" ++
    "321b1a873348e475d9fd367459bee7713a1c94674b05f29c7e3ec83b81007a2293c4cd64953e8000d83b61c5" ++
    "757e7ff80691f81ea46c36b6a44ec8c066db0c7eed1c96ff44af1174c723bcdf35f8f748090f39d257ff3ffa" ++
    "fff13fe67fc4ffa7ff37fdfffd1ff71f699492ad47a521fff3f1e53b314f663e7f8e147b396fce1697f577a3" ++
    "549d7c999743dd6c2b3b035c881024b0adbc871f1c10f9d53201d199e08d2ce66c258b77545c7904e9bae77b" ++
    "2cbd0c95f5b564019e000f98f6c1730a1a38911e8c890694143e4540395c4c630618ecc67c319f6a0f4b8840" ++
    "12c5a92cd24fbf51e97a1e179e5dc5eb589585d4cadb9c525bd90823b8f2a32d2e5293591539d30105680976" ++
    "b857aac31ae11b79c8f37d822798539f599dca26f2efd7cfda3fbe34007d93e6049790beda8748543ec72237" ++
    "d910b1c8ab9b4567422d151176a08ece245f94a497b2deca56753a1983d9d86c84984aeac326da37119762e0" ++
    "9072da048bf460ce14adba959c28ae77ed7e170c42d76557db4061dac1f8db41f70bffb99045d99e8f2b007b" ++
    "aeabf6bfc007e19e610d0ec033781337998809a76c7923224fe71390e55af92b30044f2c2e7623595e217aa4" ++
    "c96656806670e5c09a990ae15039b0cbe6b5e2ee330846089ad1cb1834c91d8e1fa8f3f68482282910f533b4" ++
    "7da80b8dadda6fc0cb974a9d703cf07887b5c13f345c007ec3de07383069e284fc142a45a1773d0cc1687ba9" ++
    "116e6441491ffc436b0149570ca358ee6788b2398b136bc8fe43f5d2fb80424f2ce8164b438f7532cfca2898" ++
    "768ad514c3c70dac60f28c0429ee288ba1669e8cf15c71fc23eb8308dffc2a7764dbd5b8ec8367af18102670" ++
    "00000f2edb877a08eeee9277a938289481e95c2c98a58992509a0b09bd4098886895cc19047ab4dfb5352ff4" ++
    "fae487b32b2c5fb97ea474dd498ee997c63cd2428112340123eac0a5ac48aed13d80b38c6e63662f5b46d21a" ++
    "e888ddc70719a1ba4089dbb96f3e857d292bfcb08007d125604e9409d7fff88bac018e57f90540f2d903e702" ++
    "0bd1321fa8584f5b98bed241bdd463fc0748f8c813f30b2be9a05f39d5a7fd4ff09ff0c002ff800037ff8ffd" ++
    "e7f9fffc9f84d4711be7f43f951f272f80568c24bd90e026ebfc4be421729de80bb207ee412580649e18a347" ++
    "8c80a348151891ebfdbe3e6fe9010756231a84c6d89f7f938060001b0fcc61c1087b41271045ec317d089c45" ++
    "c10ed2cdaebb0b35b043da9bebbbb61b974a9e0c883ce63f19323d746e7298222e431fbde4deefb574739236" ++
    "24ed713a485dcd96a7e69639d41872421fbc824d4841020b05c4530e62949a00035e21829ae2e1880dde1e87" ++
    "8f3ea085982a023abc842f20e228b1e2ac3daa445fe397c223d07759af252110a34791919ddd59c4f8a0ba68" ++
    "c334b59b968496a140011ce8ab762ce26737e52eee63dfc4fd4f90c7f226f8446909b5013b92295fc00034e3" ++
    "b8bcea27da6e639b723482a164a3e1d461b194f64b13822450931c233738cfacd5a72d016fa200e23ebcc04a" ++
    "fa7dbe29c89c1c0f97e7d65166ac5905182f0205a848710b818177b51fea83f94a44ae096a91177c296d6534" ++
    "c40006d88b1fe2439290393c6159008a44bf51826458f8ef3215ca32db151a49a02da8aafea96ff6c664cb63" ++
    "feddb4c61cd78052da3035437ca5efe2f82c25b7c9db627d70bb4431288d4b83c370e6881091e209d056d38a" ++
    "557175dc8a749e00035b0b88a42387282a720e878907a1a298cdca47108cd6a047b91712a98dacc1658997f0" ++
    "b3d959dfdbc9c74ae25718699b66c629db1580c96c06f4e1190c55c010fec7419475d78df58bc7d8ef3c3c1e" ++
    "0fc8f9136d21bb4498109f03141f10001b941c734d0115c1ba105a4abf580e0361380f6a2c1b7352277c6433" ++
    "85623f8e984b97ae57a0be63a9cc6fb2de7bbc20879ceaebfe4ff9a0005ff73fe5ffcfffa1ff23fe0ffc5fc4" ++
    "2a40d1dbbbd92a403ed0565018d250e555632c04d5a73a3a7b57d5f24b15a5213a5e2366842c73cec7cd0e23" ++
    "f7714d0c8b97354d32326c6d8b77b6dc5f34e84e076fdcbcca69ef06600105e618450341c94200ddb09a0686" ++
    "bab43c79a1f99d0420790ae6fde6791e0220f62a57a6ebc491e9af687b4899ad4e8269249a70a18c09a08fa9" ++
    "4eeef5b22113464e368b6b9b993c4313e95f10c29c8eca84d3bd296b995cfe0b9cac626ce3329d1b38553718" ++
    "553b9cc80000087d31840e486462831ab86a988cde48bfe28c3288f2188d7368cd8c8ce92c2801b91218ad88" ++
    "3471afd525ddef71864ca2b981ab75d1c9717974193a4b825a9a2ee1a389e01208e0b74fa978324c1f7f637f" ++
    "a32d8e5a290cd6ad36ddd4b84625cbf86ea8e0785b73d6269f5a780010004786d394347e214fd64028139f64" ++
    "c9295f025912177fc4f0b1402a1998d106e52e226e129fe7f703e32fd894e06ab3bf9868cb746376b3841c26" ++
    "4d68e579f06106c6c88075b867fa4825c6b155b88c0bcc69af0a6d65237da0dc9da2eaa81772c6bd4b59f3b1" ++
    "40010355b861ab42a22a03b090f03a87b4f44bc4225a19139408286f892092348438c0625ce261025e329517" ++
    "5f25ab1aacdf7b2b5a044890d5450ace20fab54f27a0354be37997ba8fcbd03a3f5c31121a492fce4ed482a4" ++
    "d6163198bd61e6334234cd11b7994e6d629bc02780000084b6d88e5e89a4a807428a3f68ed528e29290d9c92" ++
    "8d291e528f07290e06bf59db6955a97cf8a0b2dd5d36cb958036694b8ce2fbe5684e98cd15a9ee1213153192" ++
    "f81ebd10a06385fa4c3d12ea61757320e299cc90d2ce26bc03b74909c5c22e740c7670cbc9eddee94e00107c" ++
    "6983e06414a220319f085e20eec1fff86bac02575a57f9f800f4ba83eb360bd9241fb8c44f7b40bf1151be55" ++
    "83fd0d88facf93f71f2bf12a5f39df2ffe9ffc1fe8bfda0059ff240893fc37fbbff17f35927424ba5950e693" ++
    "78b35e2b4110840c99843b21218a358cb5df19748c662018362678d9a9bd6bb49ceaa71b11cae57aee9ec1c7" ++
    "d625f3b60001f28ec825114a24414d09364453511b73f38a8c4ba2f5488ff474e47365a482ec6d777b62d2e9" ++
    "6de274a36fa9152e22b8c6be0e9257091e45b5d29de0842e8df27971b66422997bc6bc25b3686eb01c99c76c" ++
    "0dcffa7b4b9f9967bb9087288000f19361d8e8e7fa47da8c01a252e917425e9e57edfd806f21c1f04a037169" ++
    "84f28ec673ab87f4d1c975f68af71a0c783acdf95d4f7a7f50f39dc3ffcaff8ffef7fe1ffd9000808fbfc67f" ++
    "92ff0df045282d657cee5a538dce4bcd44ca2113f203c9242b57c116ce9e4ac66a5e16eaa5749237824b7da7" ++
    "8214ac11cd1c99dd4511112ad4f96db24bfcc264ae13488e000000a2f439161c8fa628e1528baf68b6368b28" ++
    "48f17c81614d042cd43537014045148d491021b52d35c50e87957a1f7bd61e64098ddd2d2dadf3a90c6b2b7e" ++
    "6687d0fac089bb18ce4927b814dc7e39de9a1f19008397a4661625935140af0aa990594ee2f76718f7c0cfb2" ++
    "66d920000001359732d6652e6192d07d27aa5249e126e45409a8e731";
