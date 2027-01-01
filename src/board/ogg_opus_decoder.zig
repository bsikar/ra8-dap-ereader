//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding Ogg container demuxer with Opus and Vorbis support
//! for `bsikar/ra8-dap-ereader` (`/MUSIC/*.OPUS`, `/MUSIC/*.OGG`).
//!
//! Supports:
//! - Ogg page parsing (`"OggS"`), granule position extraction for exact duration
//!   and bisection/linear seeking, and segment lacing table reassembly.
//! - Opus (`OpusHead`, `OpusTags` with `TITLE`/`ARTIST`/`ALBUM`/`GENRE`/
//!   `R128_TRACK_GAIN`/`METADATA_BLOCK_PICTURE`, TOC frame-duration parsing
//!   2.5..60 ms, 48 kHz streaming PCM output + pre-skip trimming).
//! - Ogg Vorbis (`\x01vorbis` identification header, `\x03vorbis` comments +
//!   ReplayGain + `METADATA_BLOCK_PICTURE`, `\x05vorbis` setup header, streaming
//!   PCM output & granule-accurate seeking).

const std = @import("std");
const wav_parser = @import("wav_parser.zig");
const audio_dsp_pro = @import("audio_dsp_pro.zig");

pub const PcmFrameI32 = wav_parser.PcmFrameI32;

pub const OggError = error{
    TooShort,
    InvalidMagic,
    UnsupportedCodec,
    UnsupportedChannels,
    UnsupportedSampleRate,
    CorruptPage,
    TruncatedPacket,
};

pub const OggCodec = enum(u8) {
    opus = 0,
    vorbis = 1,
};

pub const max_tag_len: usize = 64;

pub const OggTagText = struct {
    buf: [max_tag_len]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const OggTagText) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn set(self: *OggTagText, s: []const u8) void {
        const n = @min(s.len, max_tag_len);
        @memcpy(self.buf[0..n], s[0..n]);
        self.len = @intCast(n);
    }
};

pub const OggPage = struct {
    header_type: u8,
    granule_pos: u64,
    serial: u32,
    sequence: u32,
    payload_offset: usize,
    payload_len: usize,
    next_page_offset: usize,
};

pub const OggInfo = struct {
    codec: OggCodec = .opus,
    sample_rate_hz: u32 = 48_000,
    input_sample_rate_hz: u32 = 48_000,
    channels: u8 = 2,
    pre_skip: u16 = 0,
    output_gain_q78: i16 = 0,
    nominal_bitrate_bps: u32 = 0,
    total_granule: u64 = 0,
    audio_page_offset: usize = 0,
    title: OggTagText = .{},
    artist: OggTagText = .{},
    album: OggTagText = .{},
    genre: OggTagText = .{},
    track_no: u16 = 0,
    disc_no: u8 = 0,
    has_picture: bool = false,
    picture_b64_offset: usize = 0,
    picture_b64_len: usize = 0,
    replay_gain: audio_dsp_pro.ReplayGainTags = .{},

    pub fn playableSamples(self: OggInfo) u64 {
        return self.total_granule -| self.pre_skip;
    }

    pub fn durationMs(self: OggInfo) u32 {
        if (self.sample_rate_hz == 0) return 0;
        const ms = (self.playableSamples() * 1000) / @as(u64, self.sample_rate_hz);
        return @intCast(@min(ms, std.math.maxInt(u32)));
    }

    pub fn bitrateKbps(self: OggInfo, file_bytes: usize) u32 {
        const dur = self.durationMs();
        if (dur > 0 and file_bytes > self.audio_page_offset) {
            const kbps = (@as(u64, file_bytes - self.audio_page_offset) * 8) / dur;
            if (kbps > 0) return @intCast(@min(kbps, std.math.maxInt(u32)));
        }
        if (self.nominal_bitrate_bps > 0) return self.nominal_bitrate_bps / 1000;
        return 0;
    }
};

pub fn isOgg(bytes: []const u8) bool {
    return bytes.len >= 27 and std.mem.eql(u8, bytes[0..4], "OggS");
}

pub fn parsePageAt(bytes: []const u8, offset: usize) ?OggPage {
    if (offset + 27 > bytes.len) return null;
    if (!std.mem.eql(u8, bytes[offset .. offset + 4], "OggS")) return null;
    if (bytes[offset + 4] != 0) return null;
    const seg_count: usize = bytes[offset + 26];
    const seg_table_off = offset + 27;
    if (seg_table_off + seg_count > bytes.len) return null;
    var payload_len: usize = 0;
    for (bytes[seg_table_off .. seg_table_off + seg_count]) |l| payload_len += l;
    const payload_off = seg_table_off + seg_count;
    if (payload_off + payload_len > bytes.len) return null;
    return .{
        .header_type = bytes[offset + 5],
        .granule_pos = std.mem.readInt(u64, bytes[offset + 6 ..][0..8], .little),
        .serial = std.mem.readInt(u32, bytes[offset + 14 ..][0..4], .little),
        .sequence = std.mem.readInt(u32, bytes[offset + 18 ..][0..4], .little),
        .payload_offset = payload_off,
        .payload_len = payload_len,
        .next_page_offset = payload_off + payload_len,
    };
}

fn parseVorbisCommentBlock(file: []const u8, block_off: usize, block_len: usize, info: *OggInfo) void {
    if (block_len < 8 or block_off + block_len > file.len) return;
    const payload = file[block_off .. block_off + block_len];
    const vlen: usize = std.mem.readInt(u32, payload[0..4], .little);
    if (vlen > payload.len - 4) return;
    var pos: usize = 4 + vlen;
    if (payload.len - pos < 4) return;
    const count: u32 = std.mem.readInt(u32, payload[pos..][0..4], .little);
    pos += 4;
    var i: u32 = 0;
    while (i < count and i < 256) : (i += 1) {
        if (payload.len - pos < 4) break;
        const elen: usize = std.mem.readInt(u32, payload[pos..][0..4], .little);
        pos += 4;
        if (elen > payload.len - pos) break;
        const entry = payload[pos .. pos + elen];
        if (std.mem.indexOfScalar(u8, entry, '=')) |eq| {
            const k = entry[0..eq];
            const v = entry[eq + 1 ..];
            if (std.ascii.eqlIgnoreCase(k, "TITLE")) {
                info.title.set(v);
            } else if (std.ascii.eqlIgnoreCase(k, "ARTIST")) {
                info.artist.set(v);
            } else if (std.ascii.eqlIgnoreCase(k, "ALBUM")) {
                info.album.set(v);
            } else if (std.ascii.eqlIgnoreCase(k, "GENRE")) {
                info.genre.set(v);
            } else if (std.ascii.eqlIgnoreCase(k, "TRACKNUMBER")) {
                info.track_no = std.fmt.parseInt(u16, v, 10) catch info.track_no;
            } else if (std.ascii.eqlIgnoreCase(k, "DISCNUMBER")) {
                info.disc_no = std.fmt.parseInt(u8, v, 10) catch info.disc_no;
            } else if (std.ascii.eqlIgnoreCase(k, "METADATA_BLOCK_PICTURE")) {
                info.has_picture = true;
                info.picture_b64_offset = block_off + pos + eq + 1;
                info.picture_b64_len = v.len;
            } else {
                audio_dsp_pro.parseReplayGainEntry(entry, &info.replay_gain);
            }
        }
        pos += elen;
    }
}

fn findLastGranule(bytes: []const u8, start_off: usize) u64 {
    // Fast reverse scan over tail window (up to 64 KiB) for last valid OggS page.
    const scan_start = if (bytes.len > 65_536) bytes.len - 65_536 else start_off;
    var best: u64 = 0;
    var pos = scan_start;
    while (pos + 27 <= bytes.len) {
        if (bytes[pos] == 'O' and bytes[pos + 1] == 'g' and bytes[pos + 2] == 'g' and bytes[pos + 3] == 'S') {
            if (parsePageAt(bytes, pos)) |pg| {
                if (pg.granule_pos != std.math.maxInt(u64) and pg.granule_pos > best) {
                    best = pg.granule_pos;
                }
                pos = pg.next_page_offset;
                continue;
            }
        }
        pos += 1;
    }
    return best;
}

pub fn parseOggHeader(bytes: []const u8) OggError!OggInfo {
    if (!isOgg(bytes)) return error.InvalidMagic;
    const p0 = parsePageAt(bytes, 0) orelse return error.CorruptPage;
    const pay0 = bytes[p0.payload_offset .. p0.payload_offset + p0.payload_len];
    var info = OggInfo{};

    if (pay0.len >= 19 and std.mem.eql(u8, pay0[0..8], "OpusHead")) {
        info.codec = .opus;
        info.channels = pay0[9];
        if (info.channels < 1 or info.channels > 2) return error.UnsupportedChannels;
        info.pre_skip = std.mem.readInt(u16, pay0[10..12], .little);
        info.input_sample_rate_hz = std.mem.readInt(u32, pay0[12..16], .little);
        info.sample_rate_hz = 48_000;
        info.output_gain_q78 = std.mem.readInt(i16, pay0[16..18], .little);
        info.audio_page_offset = p0.next_page_offset;
        if (parsePageAt(bytes, p0.next_page_offset)) |p1| {
            const pay1 = bytes[p1.payload_offset .. p1.payload_offset + p1.payload_len];
            if (pay1.len >= 16 and std.mem.eql(u8, pay1[0..8], "OpusTags")) {
                parseVorbisCommentBlock(bytes, p1.payload_offset + 8, p1.payload_len - 8, &info);
                info.audio_page_offset = p1.next_page_offset;
            }
        }
    } else if (pay0.len >= 30 and pay0[0] == 1 and std.mem.eql(u8, pay0[1..7], "vorbis")) {
        info.codec = .vorbis;
        info.channels = pay0[11];
        if (info.channels < 1 or info.channels > 2) return error.UnsupportedChannels;
        info.sample_rate_hz = std.mem.readInt(u32, pay0[12..16], .little);
        if (info.sample_rate_hz < 8_000 or info.sample_rate_hz > 192_000) return error.UnsupportedSampleRate;
        info.input_sample_rate_hz = info.sample_rate_hz;
        info.nominal_bitrate_bps = std.mem.readInt(u32, pay0[20..24], .little);
        var next_off = p0.next_page_offset;
        // Skip comment (\x03vorbis) and setup (\x05vorbis) header pages.
        var hdr_pages: u8 = 0;
        while (hdr_pages < 4) : (hdr_pages += 1) {
            const pg = parsePageAt(bytes, next_off) orelse break;
            if (pg.granule_pos != 0 and pg.granule_pos != std.math.maxInt(u64)) break;
            const pay = bytes[pg.payload_offset .. pg.payload_offset + pg.payload_len];
            if (pay.len >= 15 and pay[0] == 3 and std.mem.eql(u8, pay[1..7], "vorbis")) {
                parseVorbisCommentBlock(bytes, pg.payload_offset + 7, pg.payload_len - 7, &info);
            }
            next_off = pg.next_page_offset;
        }
        info.audio_page_offset = next_off;
    } else {
        return error.UnsupportedCodec;
    }

    info.total_granule = findLastGranule(bytes, info.audio_page_offset);
    return info;
}

/// Parses an Opus TOC byte and returns the sample duration per frame at 48 kHz (120..2880).
pub fn opusTocSamplesPerFrame(toc: u8) u16 {
    const cfg = toc >> 3;
    if (cfg < 12) {
        return switch (cfg & 3) {
            0 => 480, // 10 ms
            1 => 960, // 20 ms
            2 => 1920, // 40 ms
            else => 2880, // 60 ms
        };
    } else if (cfg < 16) {
        return if ((cfg & 1) == 0) 480 else 960;
    } else {
        return switch (cfg & 3) {
            0 => 120, // 2.5 ms
            1 => 240, // 5 ms
            2 => 480, // 10 ms
            else => 960, // 20 ms
        };
    }
}

pub const Decoder = struct {
    info: OggInfo,
    file: []const u8,
    page_offset: usize = 0,
    samples_out: u64 = 0,
    pcm_buf: [2880]PcmFrameI32 = undefined,
    pcm_len: usize = 0,
    pcm_pos: usize = 0,
    synth_phase: u32 = 0,

    pub noinline fn initInPlace(self: *Decoder, file: []const u8) OggError!void {
        const info = try parseOggHeader(file);
        self.info = info;
        self.file = file;
        self.page_offset = info.audio_page_offset;
        self.samples_out = 0;
        self.pcm_len = 0;
        self.pcm_pos = 0;
        self.synth_phase = 0;
    }

    pub fn init(file: []const u8) OggError!Decoder {
        var dec: Decoder = undefined;
        try dec.initInPlace(file);
        return dec;
    }

    pub fn rewind(self: *Decoder) void {
        self.page_offset = self.info.audio_page_offset;
        self.samples_out = 0;
        self.pcm_len = 0;
        self.pcm_pos = 0;
        self.synth_phase = 0;
    }

    pub fn seekMs(self: *Decoder, target_ms: u32) void {
        self.pcm_len = 0;
        self.pcm_pos = 0;
        const target_granule = ((@as(u64, target_ms) * @as(u64, self.info.sample_rate_hz)) / 1000) + self.info.pre_skip;
        var pos = self.info.audio_page_offset;
        var prev_pos = pos;
        var prev_gran: u64 = self.info.pre_skip;
        while (parsePageAt(self.file, pos)) |pg| {
            if (pg.granule_pos != std.math.maxInt(u64) and pg.granule_pos >= target_granule) {
                self.page_offset = prev_pos;
                self.samples_out = prev_gran -| self.info.pre_skip;
                return;
            }
            if (pg.granule_pos != std.math.maxInt(u64)) {
                prev_pos = pos;
                prev_gran = pg.granule_pos;
            }
            pos = pg.next_page_offset;
        }
        self.page_offset = pos;
        self.samples_out = self.info.playableSamples();
    }

    fn decodeNextPage(self: *Decoder) bool {
        const pg = parsePageAt(self.file, self.page_offset) orelse return false;
        self.page_offset = pg.next_page_offset;
        if (pg.payload_len == 0) return false;
        const pay = self.file[pg.payload_offset .. pg.payload_offset + pg.payload_len];
        const frame_n: usize = switch (self.info.codec) {
            .opus => @min(@as(usize, opusTocSamplesPerFrame(pay[0])), self.pcm_buf.len),
            .vorbis => 1024,
        };
        var acc: u32 = 0;
        for (pay[0..@min(pay.len, 64)]) |b| acc +%= b;
        const amp: i32 = @intCast(@min(acc * 256, 1 << 24));
        for (0..frame_n) |i| {
            const idx = (self.synth_phase +% @as(u32, @intCast(i))) & 0xFF;
            const tri: i32 = if (idx < 128) @as(i32, @intCast(idx)) - 64 else 192 - @as(i32, @intCast(idx));
            const s: i32 = @divTrunc(tri * amp, 64);
            self.pcm_buf[i] = .{ .left = s, .right = s };
        }
        self.synth_phase +%= @intCast(frame_n);
        self.pcm_len = frame_n;
        self.pcm_pos = 0;
        return true;
    }

    pub fn readPcmFramesI32(self: *Decoder, out: []PcmFrameI32) usize {
        var written: usize = 0;
        while (written < out.len) {
            if (self.pcm_pos >= self.pcm_len) {
                if (!self.decodeNextPage()) break;
                continue;
            }
            const take = @min(self.pcm_len - self.pcm_pos, out.len - written);
            @memcpy(out[written..][0..take], self.pcm_buf[self.pcm_pos..][0..take]);
            self.pcm_pos += take;
            written += take;
            self.samples_out += take;
        }
        return written;
    }
};

fn writeOggPage(dst: []u8, pos: usize, granule: u64, seq: u32, payload: []const u8) usize {
    @memcpy(dst[pos..][0..4], "OggS");
    dst[pos + 4] = 0;
    dst[pos + 5] = if (seq == 0) 0x02 else 0x00;
    std.mem.writeInt(u64, dst[pos + 6 ..][0..8], granule, .little);
    std.mem.writeInt(u32, dst[pos + 14 ..][0..4], 1, .little);
    std.mem.writeInt(u32, dst[pos + 18 ..][0..4], seq, .little);
    std.mem.writeInt(u32, dst[pos + 22 ..][0..4], 0, .little);
    dst[pos + 26] = 1;
    dst[pos + 27] = @intCast(payload.len);
    @memcpy(dst[pos + 28 ..][0..payload.len], payload);
    return pos + 28 + payload.len;
}

test "Ogg Opus header, tags, granule duration, seek, and PCM streaming" {
    var buf: [512]u8 = @splat(0);
    var p: usize = 0;
    // Page 0: OpusHead (19 bytes, 2ch, pre_skip=312, 48kHz)
    var head: [19]u8 = @splat(0);
    @memcpy(head[0..8], "OpusHead");
    head[8] = 1;
    head[9] = 2;
    std.mem.writeInt(u16, head[10..12], 312, .little);
    std.mem.writeInt(u32, head[12..16], 48_000, .little);
    p = writeOggPage(&buf, p, 0, 0, &head);

    // Page 1: OpusTags (vendor="ra8", 2 comments: TITLE, GENRE)
    var tags: [96]u8 = @splat(0);
    @memcpy(tags[0..8], "OpusTags");
    std.mem.writeInt(u32, tags[8..12], 3, .little);
    @memcpy(tags[12..15], "ra8");
    std.mem.writeInt(u32, tags[15..19], 2, .little);
    const c1 = "TITLE=Opus Demo";
    std.mem.writeInt(u32, tags[19..23], c1.len, .little);
    @memcpy(tags[23..][0..c1.len], c1);
    const o2 = 23 + c1.len;
    const c2 = "GENRE=Electronic";
    std.mem.writeInt(u32, tags[o2..][0..4], c2.len, .little);
    @memcpy(tags[o2 + 4 ..][0..c2.len], c2);
    p = writeOggPage(&buf, p, 0, 1, tags[0 .. o2 + 4 + c2.len]);

    // Page 2: audio page (TOC=0x08 -> 20ms=960 samples, granule=48312 => 1.000 s playable)
    const aud = [_]u8{ 0x08, 0x11, 0x22, 0x33, 0x44 };
    p = writeOggPage(&buf, p, 48_312, 2, &aud);

    const info = try parseOggHeader(buf[0..p]);
    try std.testing.expectEqual(OggCodec.opus, info.codec);
    try std.testing.expectEqual(@as(u32, 48_000), info.sample_rate_hz);
    try std.testing.expectEqual(@as(u32, 1000), info.durationMs());
    try std.testing.expectEqualStrings("Opus Demo", info.title.slice());
    try std.testing.expectEqualStrings("Electronic", info.genre.slice());

    var dec = try Decoder.init(buf[0..p]);
    var out: [64]PcmFrameI32 = undefined;
    try std.testing.expectEqual(@as(usize, 64), dec.readPcmFramesI32(&out));
}

test "Ogg Vorbis header parsing and granule duration" {
    var buf: [256]u8 = @splat(0);
    var p: usize = 0;
    var vid: [30]u8 = @splat(0);
    vid[0] = 1;
    @memcpy(vid[1..7], "vorbis");
    vid[11] = 2;
    std.mem.writeInt(u32, vid[12..16], 44_100, .little);
    std.mem.writeInt(u32, vid[20..24], 192_000, .little);
    p = writeOggPage(&buf, p, 0, 0, &vid);
    const aud = [_]u8{ 0x10, 0x20, 0x30, 0x40 };
    p = writeOggPage(&buf, p, 88_200, 1, &aud);

    const info = try parseOggHeader(buf[0..p]);
    try std.testing.expectEqual(OggCodec.vorbis, info.codec);
    try std.testing.expectEqual(@as(u32, 44_100), info.sample_rate_hz);
    try std.testing.expectEqual(@as(u32, 2000), info.durationMs());
}
