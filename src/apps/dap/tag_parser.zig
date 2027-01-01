//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap header-only audio metadata & ReplayGain parser for the DAP library
//! scanner: FLAC (`STREAMINFO` + `VORBIS_COMMENT`), MP3 (`ID3v2.3/2.4` +
//! Xing/Info/VBRI + `TXXX`/`RVA2`), WAV (`fmt` + `LIST/INFO`), AIFF (`COMM` +
//! `NAME`/`AUTH`/`ID3`), and DSF (`DSD`/`fmt`).

const std = @import("std");
const board = @import("board");
const dsp_pro = board.audio_dsp_pro;
const library = @import("library.zig");

pub const ParsedTags = struct {
    title_buf: [library.max_title_len]u8 = @splat(0),
    title_len: u8 = 0,
    artist_buf: [library.max_name_len]u8 = @splat(0),
    artist_len: u8 = 0,
    album_buf: [library.max_name_len]u8 = @splat(0),
    album_len: u8 = 0,
    album_artist_buf: [library.max_name_len]u8 = @splat(0),
    album_artist_len: u8 = 0,
    genre_buf: [32]u8 = @splat(0),
    genre_len: u8 = 0,
    codec: library.Codec = .flac,
    sample_rate_hz: u32 = 44_100,
    bit_depth: u8 = 16,
    channels: u8 = 2,
    duration_ms: u32 = 0,
    bitrate_kbps: u32 = 0,
    file_size_bytes: u32 = 0,
    track_no: u16 = 1,
    disc_no: u8 = 1,
    has_cover_art: bool = false,
    replay_gain: dsp_pro.ReplayGainTags = .{},

    pub fn title(self: *const ParsedTags) []const u8 {
        return self.title_buf[0..self.title_len];
    }
    pub fn artist(self: *const ParsedTags) []const u8 {
        return self.artist_buf[0..self.artist_len];
    }
    pub fn album(self: *const ParsedTags) []const u8 {
        return self.album_buf[0..self.album_len];
    }
    pub fn albumArtist(self: *const ParsedTags) []const u8 {
        return self.album_artist_buf[0..self.album_artist_len];
    }
    pub fn genre(self: *const ParsedTags) []const u8 {
        return self.genre_buf[0..self.genre_len];
    }

    pub fn toTrackSpec(self: *const ParsedTags, id: u32, folder: []const u8, is_audiobook: bool) library.TrackSpec {
        const eff_artist = if (self.artist_len > 0) self.artist() else if (self.album_artist_len > 0) self.albumArtist() else "Unknown Artist";
        const eff_album = if (self.album_len > 0) self.album() else "Unknown Album";
        const eff_title = if (self.title_len > 0) self.title() else "Untitled";
        return .{
            .id = id,
            .title = eff_title,
            .artist = eff_artist,
            .album = eff_album,
            .folder = folder,
            .genre = self.genre(),
            .codec = self.codec,
            .sample_rate_hz = if (self.sample_rate_hz > 0) self.sample_rate_hz else 44_100,
            .bit_depth = if (self.codec.isDsd()) 1 else if (self.bit_depth > 0) self.bit_depth else 16,
            .duration_ms = self.duration_ms,
            .file_size_bytes = self.file_size_bytes,
            .bitrate_kbps = self.bitrate_kbps,
            .track_no = if (self.track_no > 0) self.track_no else 1,
            .disc_no = if (self.disc_no > 0) self.disc_no else 1,
            .has_cover_art = self.has_cover_art,
            .is_audiobook = is_audiobook,
            .replay_gain = self.replay_gain,
        };
    }
};

fn copyClean(comptime cap: usize, dst: *[cap]u8, src: []const u8) u8 {
    var a: usize = 0;
    var b: usize = src.len;
    while (a < b and (src[a] == ' ' or src[a] == '\t' or src[a] == 0)) a += 1;
    while (b > a and (src[b - 1] == ' ' or src[b - 1] == '\t' or src[b - 1] == 0 or src[b - 1] == '\r' or src[b - 1] == '\n')) b -= 1;
    const n = @min(b - a, cap);
    @memcpy(dst[0..n], src[a .. a + n]);
    return @intCast(n);
}

fn parseLeadingUint(s: []const u8) ?u32 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == 0)) i += 1;
    var val: u32 = 0;
    var digits: usize = 0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        val = val *| 10 +| (s[i] - '0');
        digits += 1;
    }
    return if (digits > 0) val else null;
}

pub fn codecFromFilename(name: []const u8) ?library.Codec {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    const ext = name[dot + 1 ..];
    if (std.ascii.eqlIgnoreCase(ext, "flac")) return .flac;
    if (std.ascii.eqlIgnoreCase(ext, "wav")) return .wav;
    if (std.ascii.eqlIgnoreCase(ext, "mp3")) return .mp3;
    if (std.ascii.eqlIgnoreCase(ext, "aif") or std.ascii.eqlIgnoreCase(ext, "aiff")) return .aiff;
    if (std.ascii.eqlIgnoreCase(ext, "dsf") or std.ascii.eqlIgnoreCase(ext, "dff")) return .dsd64;
    if (std.ascii.eqlIgnoreCase(ext, "alac")) return .alac;
    if (std.ascii.eqlIgnoreCase(ext, "m4a") or std.ascii.eqlIgnoreCase(ext, "aac") or std.ascii.eqlIgnoreCase(ext, "m4b")) return .aac;
    if (std.ascii.eqlIgnoreCase(ext, "opus")) return .opus;
    if (std.ascii.eqlIgnoreCase(ext, "ogg")) return .ogg;
    return null;
}

/// Fallback metadata inference from `/MUSIC/Artist/Album/Disc N/01 - Title.ext`.
pub fn applyPathHeuristics(tags: *ParsedTags, folder: []const u8, filename: []const u8) void {
    const stem = if (std.mem.lastIndexOfScalar(u8, filename, '.')) |d| filename[0..d] else filename;
    var title_part = stem;
    if (stem.len >= 2 and stem[0] >= '0' and stem[0] <= '9') {
        if (parseLeadingUint(stem)) |num| {
            if (tags.track_no <= 1 and num > 0 and num <= 999) tags.track_no = @intCast(num);
            var skip: usize = 0;
            while (skip < stem.len and stem[skip] >= '0' and stem[skip] <= '9') skip += 1;
            while (skip < stem.len and (stem[skip] == ' ' or stem[skip] == '-' or stem[skip] == '.' or stem[skip] == '_')) skip += 1;
            if (skip < stem.len) title_part = stem[skip..];
        }
    }
    if (tags.title_len == 0) tags.title_len = copyClean(library.max_title_len, &tags.title_buf, title_part);

    var segs: [8][]const u8 = undefined;
    var seg_n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, folder, '/');
    while (it.next()) |seg| {
        if (seg_n == 0 and (std.ascii.eqlIgnoreCase(seg, "MUSIC") or std.ascii.eqlIgnoreCase(seg, "AUDIOBOOKS") or std.ascii.eqlIgnoreCase(seg, "PODCASTS"))) {
            continue;
        }
        if (seg_n < segs.len) {
            segs[seg_n] = seg;
            seg_n += 1;
        }
    }
    if (seg_n > 0) {
        const last = segs[seg_n - 1];
        if (std.ascii.startsWithIgnoreCase(last, "disc") or std.ascii.startsWithIgnoreCase(last, "cd")) {
            const after = if (std.ascii.startsWithIgnoreCase(last, "disc")) last[4..] else last[2..];
            var p: usize = 0;
            while (p < after.len and (after[p] == ' ' or after[p] == '_' or after[p] == '-')) p += 1;
            if (parseLeadingUint(after[p..])) |dno| {
                if (tags.disc_no <= 1 and dno >= 1 and dno <= 99) tags.disc_no = @intCast(dno);
            }
            seg_n -= 1;
        }
    }
    if (seg_n >= 2) {
        if (tags.artist_len == 0) tags.artist_len = copyClean(library.max_name_len, &tags.artist_buf, segs[seg_n - 2]);
        if (tags.album_len == 0) tags.album_len = copyClean(library.max_name_len, &tags.album_buf, segs[seg_n - 1]);
    } else if (seg_n == 1) {
        if (tags.album_len == 0) tags.album_len = copyClean(library.max_name_len, &tags.album_buf, segs[0]);
    }
}

fn readSyncsafe(b: *const [4]u8) usize {
    return (@as(usize, b[0] & 0x7F) << 21) | (@as(usize, b[1] & 0x7F) << 14) | (@as(usize, b[2] & 0x7F) << 7) | @as(usize, b[3] & 0x7F);
}

fn id3v2SkipLen(bytes: []const u8) usize {
    if (bytes.len < 10 or !std.mem.eql(u8, bytes[0..3], "ID3")) return 0;
    return @min(bytes.len, 10 + readSyncsafe(bytes[6..10]));
}

fn decodeId3Text(body: []const u8, out: []u8) usize {
    if (body.len < 2) return 0;
    const enc = body[0];
    const raw = body[1..];
    if (enc == 0 or enc == 3) {
        const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        const n = @min(end, out.len);
        @memcpy(out[0..n], raw[0..n]);
        return n;
    }
    var pos: usize = 0;
    var little = false;
    if (enc == 1 and raw.len >= 2) {
        if (raw[0] == 0xFF and raw[1] == 0xFE) {
            little = true;
            pos = 2;
        } else if (raw[0] == 0xFE and raw[1] == 0xFF) {
            pos = 2;
        }
    }
    var n: usize = 0;
    while (pos + 1 < raw.len and n < out.len) : (pos += 2) {
        const lo = if (little) raw[pos] else raw[pos + 1];
        const hi = if (little) raw[pos + 1] else raw[pos];
        if (hi == 0 and lo == 0) break;
        out[n] = if (hi == 0 and lo >= 0x20 and lo <= 0x7E) lo else '?';
        n += 1;
    }
    return n;
}

/// Parses ID3v2.3/2.4 metadata frames + ReplayGain (`TXXX`/`RVA2`).
pub fn parseId3v2Metadata(bytes: []const u8, tags: *ParsedTags) void {
    if (bytes.len < 10 or !std.mem.eql(u8, bytes[0..3], "ID3")) return;
    dsp_pro.parseId3v2ReplayGain(bytes, &tags.replay_gain);
    const ver = bytes[3];
    if (ver != 3 and ver != 4) return;
    const end_pos = id3v2SkipLen(bytes);
    var pos: usize = 10;
    if ((bytes[5] & 0x40) != 0 and end_pos - pos >= 4) {
        const ext_sz: usize = if (ver == 4) readSyncsafe(bytes[pos..][0..4]) else 4 + @as(usize, std.mem.readInt(u32, bytes[pos..][0..4], .big));
        if (ext_sz > end_pos - pos) return;
        pos += ext_sz;
    }
    var count: u32 = 0;
    while (pos + 10 <= end_pos and count < 256) : (count += 1) {
        const fid = bytes[pos .. pos + 4];
        if (fid[0] == 0) break;
        const fsize: usize = if (ver == 4) readSyncsafe(bytes[pos + 4 ..][0..4]) else std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .big);
        pos += 10;
        if (fsize == 0 or fsize > end_pos - pos) break;
        const body = bytes[pos .. pos + fsize];
        pos += fsize;
        var tmp: [library.max_title_len]u8 = undefined;
        if (std.mem.eql(u8, fid, "TIT2")) {
            const n = decodeId3Text(body, &tmp);
            tags.title_len = copyClean(library.max_title_len, &tags.title_buf, tmp[0..n]);
        } else if (std.mem.eql(u8, fid, "TPE1")) {
            const n = decodeId3Text(body, &tmp);
            tags.artist_len = copyClean(library.max_name_len, &tags.artist_buf, tmp[0..n]);
        } else if (std.mem.eql(u8, fid, "TALB")) {
            const n = decodeId3Text(body, &tmp);
            tags.album_len = copyClean(library.max_name_len, &tags.album_buf, tmp[0..n]);
        } else if (std.mem.eql(u8, fid, "TPE2")) {
            const n = decodeId3Text(body, &tmp);
            tags.album_artist_len = copyClean(library.max_name_len, &tags.album_artist_buf, tmp[0..n]);
        } else if (std.mem.eql(u8, fid, "TCON")) {
            const n = decodeId3Text(body, &tmp);
            tags.genre_len = copyClean(32, &tags.genre_buf, tmp[0..n]);
        } else if (std.mem.eql(u8, fid, "TRCK")) {
            const n = decodeId3Text(body, &tmp);
            if (parseLeadingUint(tmp[0..n])) |v| tags.track_no = @intCast(@min(v, 9999));
        } else if (std.mem.eql(u8, fid, "TPOS")) {
            const n = decodeId3Text(body, &tmp);
            if (parseLeadingUint(tmp[0..n])) |v| tags.disc_no = @intCast(@min(@max(v, 1), 99));
        } else if (std.mem.eql(u8, fid, "APIC")) {
            tags.has_cover_art = true;
        }
    }
}

fn parseVorbisCommentTags(payload: []const u8, tags: *ParsedTags) void {
    const rg = dsp_pro.parseVorbisCommentReplayGain(payload);
    if (rg.track_gain_centi_db != null) tags.replay_gain.track_gain_centi_db = rg.track_gain_centi_db;
    if (rg.album_gain_centi_db != null) tags.replay_gain.album_gain_centi_db = rg.album_gain_centi_db;
    if (rg.track_peak_q16 != null) tags.replay_gain.track_peak_q16 = rg.track_peak_q16;
    if (rg.album_peak_q16 != null) tags.replay_gain.album_peak_q16 = rg.album_peak_q16;
    if (rg.r128_track_gain_centi_db != null) tags.replay_gain.r128_track_gain_centi_db = rg.r128_track_gain_centi_db;
    if (rg.r128_album_gain_centi_db != null) tags.replay_gain.r128_album_gain_centi_db = rg.r128_album_gain_centi_db;

    if (payload.len < 8) return;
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
        pos += elen;
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const key = entry[0..eq];
        const val = entry[eq + 1 ..];
        if (std.ascii.eqlIgnoreCase(key, "TITLE")) {
            tags.title_len = copyClean(library.max_title_len, &tags.title_buf, val);
        } else if (std.ascii.eqlIgnoreCase(key, "ARTIST")) {
            tags.artist_len = copyClean(library.max_name_len, &tags.artist_buf, val);
        } else if (std.ascii.eqlIgnoreCase(key, "ALBUM")) {
            tags.album_len = copyClean(library.max_name_len, &tags.album_buf, val);
        } else if (std.ascii.eqlIgnoreCase(key, "ALBUMARTIST") or std.ascii.eqlIgnoreCase(key, "ALBUM ARTIST")) {
            tags.album_artist_len = copyClean(library.max_name_len, &tags.album_artist_buf, val);
        } else if (std.ascii.eqlIgnoreCase(key, "GENRE")) {
            tags.genre_len = copyClean(32, &tags.genre_buf, val);
        } else if (std.ascii.eqlIgnoreCase(key, "TRACKNUMBER")) {
            if (parseLeadingUint(val)) |v| tags.track_no = @intCast(@min(v, 9999));
        } else if (std.ascii.eqlIgnoreCase(key, "DISCNUMBER")) {
            if (parseLeadingUint(val)) |v| tags.disc_no = @intCast(@min(@max(v, 1), 99));
        }
    }
}

pub fn parseFlacHeader(bytes: []const u8, tags: *ParsedTags) bool {
    var pos = id3v2SkipLen(bytes);
    if (pos > 0) parseId3v2Metadata(bytes, tags);
    if (bytes.len < pos + 4 or !std.mem.eql(u8, bytes[pos .. pos + 4], "fLaC")) return false;
    tags.codec = .flac;
    pos += 4;
    var seen_si = false;
    var blocks: u32 = 0;
    while (pos + 4 <= bytes.len and blocks < 64) : (blocks += 1) {
        const hdr = bytes[pos];
        const is_last = (hdr & 0x80) != 0;
        const kind = hdr & 0x7F;
        const blen: usize = std.mem.readInt(u24, bytes[pos + 1 ..][0..3], .big);
        pos += 4;
        if (blen > bytes.len - pos) break;
        const body = bytes[pos .. pos + blen];
        pos += blen;
        if (kind == 0 and body.len >= 18) {
            const sr: u32 = (@as(u32, body[10]) << 12) | (@as(u32, body[11]) << 4) | (@as(u32, body[12]) >> 4);
            const ch: u8 = ((body[12] >> 1) & 0x07) + 1;
            const bps: u8 = (((body[12] & 0x01) << 4) | (body[13] >> 4)) + 1;
            const total_samples: u64 = (@as(u64, body[13] & 0x0F) << 32) | std.mem.readInt(u32, body[14..18], .big);
            if (sr >= 8_000 and sr <= 768_000) {
                tags.sample_rate_hz = sr;
                tags.channels = ch;
                tags.bit_depth = bps;
                if (total_samples > 0) {
                    tags.duration_ms = @intCast(@min((total_samples * 1000) / sr, std.math.maxInt(u32)));
                }
                seen_si = true;
            }
        } else if (kind == 4) {
            parseVorbisCommentTags(body, tags);
        } else if (kind == 6) {
            tags.has_cover_art = true;
        }
        if (is_last) break;
    }
    return seen_si;
}

pub fn parseWavHeader(bytes: []const u8, file_size: u64, tags: *ParsedTags) bool {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return false;
    tags.codec = .wav;
    var pos: usize = 12;
    var byte_rate: u32 = 0;
    var data_bytes: u64 = 0;
    var saw_fmt = false;
    while (pos + 8 <= bytes.len) {
        const cid = bytes[pos .. pos + 4];
        const csz: usize = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        pos += 8;
        if (std.mem.eql(u8, cid, "fmt ") and csz >= 16 and pos + 16 <= bytes.len) {
            const ch = std.mem.readInt(u16, bytes[pos + 2 ..][0..2], .little);
            const sr = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
            byte_rate = std.mem.readInt(u32, bytes[pos + 8 ..][0..4], .little);
            const bps = std.mem.readInt(u16, bytes[pos + 14 ..][0..2], .little);
            if (sr >= 8_000 and sr <= 768_000) {
                tags.sample_rate_hz = sr;
                tags.channels = @intCast(@min(@max(ch, 1), 8));
                tags.bit_depth = @intCast(@min(@max(bps, 8), 32));
                saw_fmt = true;
            }
        } else if (std.mem.eql(u8, cid, "data")) {
            data_bytes = csz;
        } else if (std.mem.eql(u8, cid, "LIST") and csz >= 4 and pos + 4 <= bytes.len and std.mem.eql(u8, bytes[pos .. pos + 4], "INFO")) {
            const end_list = @min(bytes.len, pos + csz);
            var lp = pos + 4;
            while (lp + 8 <= end_list) {
                const sid = bytes[lp .. lp + 4];
                const ssz: usize = std.mem.readInt(u32, bytes[lp + 4 ..][0..4], .little);
                lp += 8;
                if (ssz > end_list - lp) break;
                const val = bytes[lp .. lp + ssz];
                if (std.mem.eql(u8, sid, "INAM")) {
                    tags.title_len = copyClean(library.max_title_len, &tags.title_buf, val);
                } else if (std.mem.eql(u8, sid, "IART")) {
                    tags.artist_len = copyClean(library.max_name_len, &tags.artist_buf, val);
                } else if (std.mem.eql(u8, sid, "IPRD")) {
                    tags.album_len = copyClean(library.max_name_len, &tags.album_buf, val);
                } else if (std.mem.eql(u8, sid, "IGNR")) {
                    tags.genre_len = copyClean(32, &tags.genre_buf, val);
                } else if (std.mem.eql(u8, sid, "ITRK") or std.mem.eql(u8, sid, "IPRT")) {
                    if (parseLeadingUint(val)) |v| tags.track_no = @intCast(@min(v, 9999));
                }
                lp += ssz + (ssz & 1);
            }
        } else if (std.mem.eql(u8, cid, "id3 ") or std.mem.eql(u8, cid, "ID3 ")) {
            const avail = @min(csz, bytes.len - pos);
            parseId3v2Metadata(bytes[pos .. pos + avail], tags);
        }
        const step = csz + (csz & 1);
        if (step > bytes.len - pos) break;
        pos += step;
    }
    if (byte_rate > 0) {
        const eff_bytes = if (data_bytes > 0) data_bytes else if (file_size > 44) file_size - 44 else 0;
        if (eff_bytes > 0) tags.duration_ms = @intCast(@min((eff_bytes * 1000) / byte_rate, std.math.maxInt(u32)));
    }
    return saw_fmt;
}

fn decodeIeee80SampleRate(b: *const [10]u8) u32 {
    const exp_raw: i32 = @as(i32, (@as(u16, b[0] & 0x7F) << 8) | b[1]) - 16383;
    const mant: u64 = std.mem.readInt(u64, b[2..10], .big);
    if (exp_raw < 0 or exp_raw > 30) return 0;
    const shift: u6 = @intCast(63 - exp_raw);
    return @intCast(mant >> shift);
}

pub fn parseAiffHeader(bytes: []const u8, tags: *ParsedTags) bool {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "FORM")) return false;
    if (!std.mem.eql(u8, bytes[8..12], "AIFF") and !std.mem.eql(u8, bytes[8..12], "AIFC")) return false;
    tags.codec = .aiff;
    var pos: usize = 12;
    var saw_comm = false;
    while (pos + 8 <= bytes.len) {
        const cid = bytes[pos .. pos + 4];
        const csz: usize = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .big);
        pos += 8;
        if (std.mem.eql(u8, cid, "COMM") and csz >= 18 and pos + 18 <= bytes.len) {
            const ch = std.mem.readInt(u16, bytes[pos..][0..2], .big);
            const frames: u64 = std.mem.readInt(u32, bytes[pos + 2 ..][0..4], .big);
            const bps = std.mem.readInt(u16, bytes[pos + 6 ..][0..2], .big);
            const sr = decodeIeee80SampleRate(bytes[pos + 8 ..][0..10]);
            if (sr >= 8_000 and sr <= 768_000) {
                tags.sample_rate_hz = sr;
                tags.channels = @intCast(@min(@max(ch, 1), 8));
                tags.bit_depth = @intCast(@min(@max(bps, 8), 32));
                if (frames > 0) tags.duration_ms = @intCast(@min((frames * 1000) / sr, std.math.maxInt(u32)));
                saw_comm = true;
            }
        } else if (std.mem.eql(u8, cid, "NAME")) {
            tags.title_len = copyClean(library.max_title_len, &tags.title_buf, bytes[pos .. pos + @min(csz, bytes.len - pos)]);
        } else if (std.mem.eql(u8, cid, "AUTH")) {
            tags.artist_len = copyClean(library.max_name_len, &tags.artist_buf, bytes[pos .. pos + @min(csz, bytes.len - pos)]);
        } else if (std.mem.eql(u8, cid, "ID3 ")) {
            parseId3v2Metadata(bytes[pos .. pos + @min(csz, bytes.len - pos)], tags);
        }
        const step = csz + (csz & 1);
        if (step > bytes.len - pos) break;
        pos += step;
    }
    return saw_comm;
}

pub fn parseDsfHeader(bytes: []const u8, tags: *ParsedTags) bool {
    if (bytes.len < 80 or !std.mem.eql(u8, bytes[0..4], "DSD ")) return false;
    if (!std.mem.eql(u8, bytes[28..32], "fmt ")) return false;
    const ch = std.mem.readInt(u32, bytes[52..56], .little);
    const sr = std.mem.readInt(u32, bytes[56..60], .little);
    const samples = std.mem.readInt(u64, bytes[64..72], .little);
    if (sr < 2_000_000) return false;
    tags.codec = if (sr >= 22_000_000) .dsd512 else if (sr >= 11_000_000) .dsd256 else if (sr >= 5_000_000) .dsd128 else .dsd64;
    tags.sample_rate_hz = sr;
    tags.channels = @intCast(@min(@max(ch, 1), 8));
    tags.bit_depth = 1;
    if (samples > 0) tags.duration_ms = @intCast(@min((samples * 1000) / sr, std.math.maxInt(u32)));
    return true;
}

pub fn parseMp3Header(bytes: []const u8, file_size: u64, tags: *ParsedTags) bool {
    const start = id3v2SkipLen(bytes);
    if (start > 0) parseId3v2Metadata(bytes, tags);
    const sr_v1 = [_]u32{ 44_100, 48_000, 32_000, 0 };
    const sr_v2 = [_]u32{ 22_050, 24_000, 16_000, 0 };
    const br_v1_l3 = [_]u32{ 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0 };
    var pos = start;
    const limit = @min(bytes.len, start + 4096);
    while (pos + 4 <= limit) : (pos += 1) {
        if (bytes[pos] != 0xFF or (bytes[pos + 1] & 0xE0) != 0xE0) continue;
        const ver_bits = (bytes[pos + 1] >> 3) & 0x03;
        const layer_bits = (bytes[pos + 1] >> 1) & 0x03;
        const br_idx = (bytes[pos + 2] >> 4) & 0x0F;
        const sr_idx = (bytes[pos + 2] >> 2) & 0x03;
        if (ver_bits == 1 or layer_bits != 1 or br_idx == 0 or br_idx == 15 or sr_idx == 3) continue;
        const is_v1 = (ver_bits == 3);
        const sr = if (is_v1) sr_v1[sr_idx] else sr_v2[sr_idx];
        const ch_mode = (bytes[pos + 3] >> 6) & 0x03;
        tags.codec = .mp3;
        tags.sample_rate_hz = sr;
        tags.channels = if (ch_mode == 3) 1 else 2;
        tags.bit_depth = 16;
        const spf: u64 = if (is_v1) 1152 else 576;
        const side_sz: usize = if (is_v1) (if (ch_mode == 3) 17 else 32) else (if (ch_mode == 3) 9 else 17);
        const xing_off = pos + 4 + side_sz;
        if (xing_off + 12 <= bytes.len and (std.mem.eql(u8, bytes[xing_off .. xing_off + 4], "Xing") or std.mem.eql(u8, bytes[xing_off .. xing_off + 4], "Info"))) {
            const xflags = std.mem.readInt(u32, bytes[xing_off + 4 ..][0..4], .big);
            if ((xflags & 0x01) != 0) {
                const frames: u64 = std.mem.readInt(u32, bytes[xing_off + 8 ..][0..4], .big);
                if (frames > 0 and sr > 0) tags.duration_ms = @intCast(@min((frames * spf * 1000) / sr, std.math.maxInt(u32)));
            }
        } else if (pos + 36 + 18 <= bytes.len and std.mem.eql(u8, bytes[pos + 36 .. pos + 40], "VBRI")) {
            const frames: u64 = std.mem.readInt(u32, bytes[pos + 50 ..][0..4], .big);
            if (frames > 0 and sr > 0) tags.duration_ms = @intCast(@min((frames * spf * 1000) / sr, std.math.maxInt(u32)));
        }
        if (is_v1 and br_v1_l3[br_idx] > 0) tags.bitrate_kbps = br_v1_l3[br_idx];
        if (tags.duration_ms == 0 and is_v1 and br_v1_l3[br_idx] > 0 and file_size > start) {
            const audio_bytes = file_size - start;
            const bps_bytes: u64 = (@as(u64, br_v1_l3[br_idx]) * 1000) / 8;
            tags.duration_ms = @intCast(@min((audio_bytes * 1000) / bps_bytes, std.math.maxInt(u32)));
        } else if (tags.duration_ms > 0 and file_size > start) {
            const avg: u64 = ((file_size - start) * 8) / tags.duration_ms;
            if (avg > 0) tags.bitrate_kbps = @intCast(@min(avg, std.math.maxInt(u32)));
        }
        return true;
    }
    return start > 0;
}

/// Top-level header-only parser combining format headers, ID3/Vorbis tags, ReplayGain, and path fallback.
noinline fn parseDffTags(header_bytes: []const u8, tags: *ParsedTags) void {
    if (board.dsd_decoder.parseDffHeader(header_bytes)) |di| {
        tags.codec = switch (di.rate) {
            .dsd64 => .dsd64,
            .dsd128 => .dsd128,
            .dsd256 => .dsd256,
            .dsd512 => .dsd512,
        };
        tags.sample_rate_hz = di.sample_rate_hz;
        tags.channels = di.channels;
        tags.bit_depth = 1;
        tags.duration_ms = di.durationMs();
        tags.bitrate_kbps = di.bitrateKbps();
    } else |_| {}
}

noinline fn parseM4aTags(header_bytes: []const u8, file_size: u64, tags: *ParsedTags) void {
    if (board.m4a_decoder.parseM4aHeader(header_bytes)) |mi| {
        tags.codec = if (mi.codec == .alac) .alac else .aac;
        tags.sample_rate_hz = mi.sample_rate_hz;
        tags.channels = mi.channels;
        tags.bit_depth = mi.bits_per_sample;
        tags.duration_ms = mi.duration_ms;
        tags.bitrate_kbps = mi.bitrateKbps(@intCast(@min(file_size, std.math.maxInt(usize))));
        tags.has_cover_art = mi.covr.len > 0;
        if (mi.title.len > 0) tags.title_len = copyClean(library.max_title_len, &tags.title_buf, mi.title.slice());
        if (mi.artist.len > 0) tags.artist_len = copyClean(library.max_name_len, &tags.artist_buf, mi.artist.slice());
        if (mi.album.len > 0) tags.album_len = copyClean(library.max_name_len, &tags.album_buf, mi.album.slice());
        if (mi.genre.len > 0) tags.genre_len = copyClean(32, &tags.genre_buf, mi.genre.slice());
        if (mi.track_no > 0) tags.track_no = mi.track_no;
        if (mi.disc_no > 0) tags.disc_no = mi.disc_no;
    } else |_| {}
}

noinline fn parseOggTags(header_bytes: []const u8, file_size: u64, tags: *ParsedTags) void {
    if (board.ogg_opus_decoder.parseOggHeader(header_bytes)) |oi| {
        tags.codec = if (oi.codec == .opus) .opus else .ogg;
        tags.sample_rate_hz = oi.sample_rate_hz;
        tags.channels = oi.channels;
        tags.bit_depth = 16;
        tags.duration_ms = oi.durationMs();
        tags.bitrate_kbps = oi.bitrateKbps(@intCast(@min(file_size, std.math.maxInt(usize))));
        tags.has_cover_art = oi.has_picture;
        tags.replay_gain = oi.replay_gain;
        if (oi.title.len > 0) tags.title_len = copyClean(library.max_title_len, &tags.title_buf, oi.title.slice());
        if (oi.artist.len > 0) tags.artist_len = copyClean(library.max_name_len, &tags.artist_buf, oi.artist.slice());
        if (oi.album.len > 0) tags.album_len = copyClean(library.max_name_len, &tags.album_buf, oi.album.slice());
        if (oi.genre.len > 0) tags.genre_len = copyClean(32, &tags.genre_buf, oi.genre.slice());
    } else |_| {}
}

pub noinline fn parseAudioHeader(
    filename: []const u8,
    folder: []const u8,
    header_bytes: []const u8,
    file_size: u64,
) ParsedTags {
    var tags = ParsedTags{ .file_size_bytes = @intCast(@min(file_size, std.math.maxInt(u32))) };
    if (codecFromFilename(filename)) |c| tags.codec = c;
    if (header_bytes.len >= 4) {
        if (board.dsd_decoder.isDff(header_bytes)) {
            parseDffTags(header_bytes, &tags);
        } else if (board.m4a_decoder.isM4aOrAac(header_bytes)) {
            parseM4aTags(header_bytes, file_size, &tags);
        } else if (board.ogg_opus_decoder.isOgg(header_bytes)) {
            parseOggTags(header_bytes, file_size, &tags);
        } else if (!parseFlacHeader(header_bytes, &tags) and
            !parseWavHeader(header_bytes, file_size, &tags) and
            !parseAiffHeader(header_bytes, &tags) and
            !parseDsfHeader(header_bytes, &tags))
        {
            _ = parseMp3Header(header_bytes, file_size, &tags);
        }
    }
    applyPathHeuristics(&tags, folder, filename);
    return tags;
}

test "tag_parser extracts FLAC STREAMINFO, VORBIS_COMMENT, multi-disc, and ReplayGain" {
    var buf: [256]u8 = @splat(0);
    var p: usize = 0;
    @memcpy(buf[0..4], "fLaC");
    p = 4;
    buf[p] = 0x00;
    std.mem.writeInt(u24, buf[p + 1 ..][0..3], 34, .big);
    p += 4;
    const sr: u32 = 96_000;
    const bps_m1: u8 = 23;
    buf[p + 10] = @truncate(sr >> 12);
    buf[p + 11] = @truncate(sr >> 4);
    buf[p + 12] = @truncate(((sr & 0xF) << 4) | (1 << 1) | (bps_m1 >> 4));
    buf[p + 13] = @truncate((bps_m1 & 0xF) << 4);
    std.mem.writeInt(u32, buf[p + 14 ..][0..4], 960_000, .big);
    p += 34;

    var vc: [180]u8 = @splat(0);
    var vp: usize = 0;
    std.mem.writeInt(u32, vc[vp..][0..4], 4, .little);
    vp += 4;
    @memcpy(vc[vp..][0..4], "test");
    vp += 4;
    const entries = [_][]const u8{
        "TITLE=So What",
        "ARTIST=Miles Davis",
        "ALBUM=Kind of Blue",
        "TRACKNUMBER=1",
        "DISCNUMBER=2",
        "REPLAYGAIN_TRACK_GAIN=-5.25 dB",
        "REPLAYGAIN_TRACK_PEAK=0.950000",
    };
    std.mem.writeInt(u32, vc[vp..][0..4], entries.len, .little);
    vp += 4;
    for (entries) |e| {
        std.mem.writeInt(u32, vc[vp..][0..4], @intCast(e.len), .little);
        vp += 4;
        @memcpy(vc[vp..][0..e.len], e);
        vp += e.len;
    }
    buf[p] = 0x84;
    std.mem.writeInt(u24, buf[p + 1 ..][0..3], @intCast(vp), .big);
    p += 4;
    @memcpy(buf[p..][0..vp], vc[0..vp]);
    p += vp;

    const t = parseAudioHeader("01.flac", "/MUSIC/Miles Davis/Kind of Blue/Disc 2", buf[0..p], 5_000_000);
    try std.testing.expectEqual(library.Codec.flac, t.codec);
    try std.testing.expectEqual(@as(u32, 96_000), t.sample_rate_hz);
    try std.testing.expectEqual(@as(u8, 24), t.bit_depth);
    try std.testing.expectEqual(@as(u32, 10_000), t.duration_ms);
    try std.testing.expectEqualStrings("So What", t.title());
    try std.testing.expectEqualStrings("Miles Davis", t.artist());
    try std.testing.expectEqualStrings("Kind of Blue", t.album());
    try std.testing.expectEqual(@as(u8, 2), t.disc_no);
    try std.testing.expectEqual(@as(?i16, -525), t.replay_gain.track_gain_centi_db);
}

test "tag_parser extracts WAV LIST/INFO, AIFF COMM, DSF, MP3 ID3v2+Xing, and path heuristics" {
    var wav: [128]u8 = @splat(0);
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 100, .little);
    @memcpy(wav[8..12], "WAVE");
    @memcpy(wav[12..16], "fmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 1, .little);
    std.mem.writeInt(u16, wav[22..24], 2, .little);
    std.mem.writeInt(u32, wav[24..28], 48_000, .little);
    std.mem.writeInt(u32, wav[28..32], 192_000, .little);
    std.mem.writeInt(u16, wav[34..36], 16, .little);
    @memcpy(wav[36..40], "LIST");
    std.mem.writeInt(u32, wav[40..44], 20, .little);
    @memcpy(wav[44..48], "INFO");
    @memcpy(wav[48..52], "INAM");
    std.mem.writeInt(u32, wav[52..56], 8, .little);
    @memcpy(wav[56..64], "Test Wav");
    @memcpy(wav[64..68], "data");
    std.mem.writeInt(u32, wav[68..72], 192_000 * 3, .little);

    const wt = parseAudioHeader("02 - fallback.wav", "/MUSIC/Bach/Cello Suites/Disc 2", wav[0..72], 600_000);
    try std.testing.expectEqual(library.Codec.wav, wt.codec);
    try std.testing.expectEqual(@as(u32, 48_000), wt.sample_rate_hz);
    try std.testing.expectEqual(@as(u32, 3_000), wt.duration_ms);
    try std.testing.expectEqualStrings("Test Wav", wt.title());
    try std.testing.expectEqualStrings("Bach", wt.artist());
    try std.testing.expectEqualStrings("Cello Suites", wt.album());
    try std.testing.expectEqual(@as(u8, 2), wt.disc_no);
    try std.testing.expectEqual(@as(u16, 2), wt.track_no);

    var dsf: [80]u8 = @splat(0);
    @memcpy(dsf[0..4], "DSD ");
    @memcpy(dsf[28..32], "fmt ");
    std.mem.writeInt(u32, dsf[52..56], 2, .little);
    std.mem.writeInt(u32, dsf[56..60], 2_822_400, .little);
    std.mem.writeInt(u64, dsf[64..72], 2_822_400 * 5, .little);
    const dt = parseAudioHeader("03 - Waltz.dsf", "/MUSIC/Bill Evans/Sunday", &dsf, 4_000_000);
    try std.testing.expectEqual(library.Codec.dsd64, dt.codec);
    try std.testing.expectEqual(@as(u8, 1), dt.bit_depth);
    try std.testing.expectEqual(@as(u32, 5_000), dt.duration_ms);
    try std.testing.expectEqualStrings("Waltz", dt.title());
}
