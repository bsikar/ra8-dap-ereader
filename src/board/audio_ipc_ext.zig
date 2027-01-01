//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Extended CPU0 <-> CPU1 shared-SRAM audio DSP control block, AutoEQ PEQ
//! text parser, and ID3v2 ReplayGain (`TXXX`/`RVA2`) parser.
//!
//! Placed in non-cacheable `IPC_RESERVED_TAIL` at `reserved_tail.base + 0x1200`
//! (`0x2218_D600`), strictly disjoint from `PcmStagingCtrl` (`0x2218_C400`),
//! `MicRxRing` (`0x2218_C500..0x2218_D53F`), and `Riic0BusLock` (`0x2218_FFE0`).

const std = @import("std");
const builtin = @import("builtin");
const ipc_layout = @import("ipc_layout.zig");
const dsp_pro = @import("audio_dsp_pro.zig");

pub const audio_dsp_ext_magic: u32 = 0x5241_3845; // "RA8E"
pub const audio_dsp_ext_addr: usize = ipc_layout.reserved_tail.base + 0x1200;

pub const ExtRgFlags = struct {
    pub const has_track_gain: u8 = 1 << 0;
    pub const has_album_gain: u8 = 1 << 1;
    pub const has_track_peak: u8 = 1 << 2;
    pub const has_album_peak: u8 = 1 << 3;
    pub const has_r128_track: u8 = 1 << 4;
    pub const has_r128_album: u8 = 1 << 5;
    pub const prevent_clipping: u8 = 1 << 6;
};

/// Shared-SRAM CPU0 -> CPU1 extended DSP/DAC/mic control block (128 bytes = 4 cachelines).
/// Written by CPU0 with seqlock odd/even `seq` transitions and `dsb sy`; read by CPU1.
pub const AudioDspExtIpc = extern struct {
    magic: u32 align(32) = audio_dsp_ext_magic,
    seq: u32 = 0,
    // EQ headroom preamp (independent of ReplayGain) + optional full PEQ override.
    eq_preamp_tenth_db: i16 = 0,
    eq_peq_override: u8 = 0,
    // ES9039Q2M DAC filter (0..7) & THD C2/C3 compensation.
    dac_filter: u8 = @backingInt(dsp_pro.DacFilterPreset.linear_phase_fast_apodizing),
    thd_enabled: u8 = 0,
    mic_muted: u8 = 0,
    mic_active: u8 = 0,
    rg_flags: u8 = ExtRgFlags.prevent_clipping,
    thd_c2_ch1: i16 = 0,
    thd_c2_ch2: i16 = 0,
    thd_c3_ch1: i16 = 0,
    thd_c3_ch2: i16 = 0,
    // ReplayGain / EBU R128 tags and dedicated loudness preamp (separate from EQ).
    rg_preamp_tenth_db: i16 = 0,
    rg_track_gain_centi_db: i16 = 0,
    rg_album_gain_centi_db: i16 = 0,
    r128_track_gain_centi_db: i16 = 0,
    r128_album_gain_centi_db: i16 = 0,
    _pad0: i16 = 0,
    rg_track_peak_q16: u32 = 0,
    rg_album_peak_q16: u32 = 0,
    rg_track_id: u32 = 0,
    // Optional 10-band custom PEQ parameters (active when eq_peq_override != 0).
    peq_freq_hz: [dsp_pro.eq_band_count]u16 = .{ 31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000 },
    peq_q_milli: [dsp_pro.eq_band_count]u16 = .{ 707, 1414, 1414, 1414, 1414, 1414, 1414, 1414, 1414, 707 },
    peq_gain_tenth_db: [dsp_pro.eq_band_count]i16 = @splat(0),
    peq_kind: [dsp_pro.eq_band_count]u8 = .{ 2, 1, 1, 1, 1, 1, 1, 1, 1, 3 },
    balance_half_db: i8 = 0, // -20..+20 (-10.0..+10.0 dB in 0.5 dB steps)
    mono_downmix: u8 = 0,

    pub fn dacFilter(self: *const AudioDspExtIpc) dsp_pro.DacFilterPreset {
        return @fromBackingInt(@as(u3, @truncate(self.dac_filter)));
    }

    pub fn thdComp(self: *const AudioDspExtIpc) dsp_pro.ThdCompConfig {
        return .{
            .c2_ch1 = std.math.clamp(self.thd_c2_ch1, -dsp_pro.ThdCompConfig.max_coeff, dsp_pro.ThdCompConfig.max_coeff),
            .c2_ch2 = std.math.clamp(self.thd_c2_ch2, -dsp_pro.ThdCompConfig.max_coeff, dsp_pro.ThdCompConfig.max_coeff),
            .c3_ch1 = std.math.clamp(self.thd_c3_ch1, -dsp_pro.ThdCompConfig.max_coeff, dsp_pro.ThdCompConfig.max_coeff),
            .c3_ch2 = std.math.clamp(self.thd_c3_ch2, -dsp_pro.ThdCompConfig.max_coeff, dsp_pro.ThdCompConfig.max_coeff),
            .enabled = self.thd_enabled != 0,
        };
    }

    pub fn replayGainTags(self: *const AudioDspExtIpc) dsp_pro.ReplayGainTags {
        return .{
            .track_gain_centi_db = if ((self.rg_flags & ExtRgFlags.has_track_gain) != 0) self.rg_track_gain_centi_db else null,
            .album_gain_centi_db = if ((self.rg_flags & ExtRgFlags.has_album_gain) != 0) self.rg_album_gain_centi_db else null,
            .track_peak_q16 = if ((self.rg_flags & ExtRgFlags.has_track_peak) != 0 and self.rg_track_peak_q16 > 0) self.rg_track_peak_q16 else null,
            .album_peak_q16 = if ((self.rg_flags & ExtRgFlags.has_album_peak) != 0 and self.rg_album_peak_q16 > 0) self.rg_album_peak_q16 else null,
            .r128_track_gain_centi_db = if ((self.rg_flags & ExtRgFlags.has_r128_track) != 0) self.r128_track_gain_centi_db else null,
            .r128_album_gain_centi_db = if ((self.rg_flags & ExtRgFlags.has_r128_album) != 0) self.r128_album_gain_centi_db else null,
        };
    }

    pub fn setReplayGainTags(self: *AudioDspExtIpc, tags: dsp_pro.ReplayGainTags, prevent_clipping: bool) void {
        var f: u8 = if (prevent_clipping) ExtRgFlags.prevent_clipping else 0;
        if (tags.track_gain_centi_db) |g| {
            f |= ExtRgFlags.has_track_gain;
            self.rg_track_gain_centi_db = g;
        } else self.rg_track_gain_centi_db = 0;
        if (tags.album_gain_centi_db) |g| {
            f |= ExtRgFlags.has_album_gain;
            self.rg_album_gain_centi_db = g;
        } else self.rg_album_gain_centi_db = 0;
        if (tags.track_peak_q16) |p| {
            f |= ExtRgFlags.has_track_peak;
            self.rg_track_peak_q16 = p;
        } else self.rg_track_peak_q16 = 0;
        if (tags.album_peak_q16) |p| {
            f |= ExtRgFlags.has_album_peak;
            self.rg_album_peak_q16 = p;
        } else self.rg_album_peak_q16 = 0;
        if (tags.r128_track_gain_centi_db) |g| {
            f |= ExtRgFlags.has_r128_track;
            self.r128_track_gain_centi_db = g;
        } else self.r128_track_gain_centi_db = 0;
        if (tags.r128_album_gain_centi_db) |g| {
            f |= ExtRgFlags.has_r128_album;
            self.r128_album_gain_centi_db = g;
        } else self.r128_album_gain_centi_db = 0;
        self.rg_flags = f;
    }

    pub fn peqBandSpec(self: *const AudioDspExtIpc, idx: usize) dsp_pro.EqBandSpec {
        const kind_raw = self.peq_kind[idx];
        const kind: dsp_pro.EqFilterKind = if (kind_raw <= 3) @fromBackingInt(@as(u8, kind_raw)) else .peaking;
        return .{
            .kind = kind,
            .freq_hz = self.peq_freq_hz[idx],
            .q_milli = self.peq_q_milli[idx],
            .gain_tenth_db = std.math.clamp(self.peq_gain_tenth_db[idx], -180, 180),
            .enabled = kind != .bypass,
        };
    }
};

comptime {
    if (@sizeOf(AudioDspExtIpc) > 256) @compileError("AudioDspExtIpc exceeds 256-byte budget");
    if (audio_dsp_ext_addr % 32 != 0) @compileError("audio_dsp_ext_addr must be 32B aligned");
    if (audio_dsp_ext_addr < ipc_layout.reserved_tail.base + 0x1140) @compileError("AudioDspExtIpc overlaps MicRxRing");
    if (audio_dsp_ext_addr + @sizeOf(AudioDspExtIpc) > ipc_layout.riic0_lock_addr) @compileError("AudioDspExtIpc overlaps Riic0BusLock");
}

inline fn ipcBarrier() void {
    if (builtin.cpu.arch == .thumb) {
        asm volatile ("dsb sy" ::: .{ .memory = true });
    }
}

var host_audio_dsp_ext: AudioDspExtIpc = .{};

pub fn audioDspExtPtr() *volatile AudioDspExtIpc {
    if (builtin.os.tag == .freestanding) {
        return @ptrFromInt(audio_dsp_ext_addr);
    }
    return &host_audio_dsp_ext;
}

/// CPU0 seqlock publisher: writes a complete `AudioDspExtIpc` snapshot atomically.
pub fn publishAudioDspExt(dst: *volatile AudioDspExtIpc, src: AudioDspExtIpc) void {
    const prev_seq = if (dst.magic == audio_dsp_ext_magic) dst.seq else 0;
    const odd_seq = (prev_seq +% 1) | 1;
    var even_seq = odd_seq +% 1;
    if (even_seq == 0) even_seq = 2;
    dst.magic = audio_dsp_ext_magic;
    dst.seq = odd_seq;
    ipcBarrier();
    var copy = src;
    copy.magic = audio_dsp_ext_magic;
    copy.seq = odd_seq;
    const dst_words: [*]volatile u32 = @ptrCast(@alignCast(dst));
    const src_words: [*]const u32 = @ptrCast(@alignCast(&copy));
    const n_words = @sizeOf(AudioDspExtIpc) / 4;
    for (2..n_words) |i| {
        dst_words[i] = src_words[i];
    }
    ipcBarrier();
    dst.seq = even_seq;
    ipcBarrier();
}

/// CPU1 seqlock reader: returns a consistent snapshot when valid, or `null` if uninitialized/torn.
pub fn readAudioDspExt(src: *const volatile AudioDspExtIpc) ?AudioDspExtIpc {
    const src_words: [*]const volatile u32 = @ptrCast(@alignCast(src));
    const n_words = @sizeOf(AudioDspExtIpc) / 4;
    for (0..8) |_| {
        const seq1 = src.seq;
        if (seq1 == 0 or (seq1 & 1) != 0) continue;
        ipcBarrier();
        if (src.magic != audio_dsp_ext_magic) return null;
        var out: AudioDspExtIpc = undefined;
        const out_words: [*]u32 = @ptrCast(@alignCast(&out));
        for (0..n_words) |i| out_words[i] = src_words[i];
        ipcBarrier();
        if (src.seq == seq1 and out.magic == audio_dsp_ext_magic) {
            out.seq = seq1;
            return out;
        }
    }
    return null;
}

/// Parsed AutoEQ `/STATE/PEQ/*.txt` parametric EQ profile (up to 10 biquad bands).
pub const AutoEqProfile = struct {
    preamp_tenth_db: i16 = 0,
    band_count: u8 = 0,
    bands: [dsp_pro.eq_band_count]dsp_pro.EqBandSpec = @splat(.{}),
};

fn trimWs(s: []const u8) []const u8 {
    var a: usize = 0;
    var b: usize = s.len;
    while (a < b and (s[a] == ' ' or s[a] == '\t' or s[a] == '\r' or s[a] == '\n')) a += 1;
    while (b > a and (s[b - 1] == ' ' or s[b - 1] == '\t' or s[b - 1] == '\r' or s[b - 1] == '\n')) b -= 1;
    return s[a..b];
}

fn parseSignedScaled(raw: []const u8, scale: u32) ?i32 {
    const s = trimWs(raw);
    if (s.len == 0) return null;
    var neg = false;
    var i: usize = 0;
    if (s[i] == '-') {
        neg = true;
        i += 1;
    } else if (s[i] == '+') i += 1;
    var whole: u64 = 0;
    var digits: usize = 0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        whole = @min(whole * 10 + (s[i] - '0'), 1_000_000);
        digits += 1;
    }
    var fnum: u64 = 0;
    var fden: u64 = 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            if (fden < 1_000_000) {
                fnum = fnum * 10 + (s[i] - '0');
                fden *= 10;
            }
            digits += 1;
        }
    }
    if (digits == 0) return null;
    const mag: i64 = @intCast(whole * scale + (fnum * scale + fden / 2) / fden);
    const signed = if (neg) -mag else mag;
    return @intCast(std.math.clamp(signed, std.math.minInt(i32), std.math.maxInt(i32)));
}

/// Zero-heap parser for EqualizerAPO / AutoEQ `/STATE/PEQ/*.txt` profiles.
pub fn parseAutoEqTxt(text: []const u8) AutoEqProfile {
    var prof = AutoEqProfile{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = trimWs(raw_line);
        if (line.len == 0 or line[0] == '#') continue;
        if (std.ascii.startsWithIgnoreCase(line, "Preamp:")) {
            const rest = trimWs(line["Preamp:".len..]);
            var tok_it = std.mem.tokenizeAny(u8, rest, " \t");
            if (tok_it.next()) |num_s| {
                if (parseSignedScaled(num_s, 10)) |v| {
                    prof.preamp_tenth_db = @intCast(std.math.clamp(v, -240, 120));
                }
            }
            continue;
        }
        if (!std.ascii.startsWithIgnoreCase(line, "Filter")) continue;
        if (prof.band_count >= dsp_pro.eq_band_count) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        var it = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
        const on_off = it.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(on_off, "ON")) continue;
        const ftype = it.next() orelse continue;
        const kind: dsp_pro.EqFilterKind = if (std.ascii.eqlIgnoreCase(ftype, "PK") or std.ascii.eqlIgnoreCase(ftype, "PEQ"))
            .peaking
        else if (std.ascii.eqlIgnoreCase(ftype, "LSC") or std.ascii.eqlIgnoreCase(ftype, "LS"))
            .low_shelf
        else if (std.ascii.eqlIgnoreCase(ftype, "HSC") or std.ascii.eqlIgnoreCase(ftype, "HS"))
            .high_shelf
        else
            continue;
        var freq_hz: u32 = 1_000;
        var gain_tenth_db: i16 = 0;
        var q_milli: u16 = 1_000;
        while (it.next()) |tok| {
            if (std.ascii.eqlIgnoreCase(tok, "Fc")) {
                if (it.next()) |v| {
                    if (parseSignedScaled(v, 1)) |f| freq_hz = @intCast(std.math.clamp(f, 20, 20_000));
                }
            } else if (std.ascii.eqlIgnoreCase(tok, "Gain")) {
                if (it.next()) |v| {
                    if (parseSignedScaled(v, 10)) |g| gain_tenth_db = @intCast(std.math.clamp(g, -180, 180));
                }
            } else if (std.ascii.eqlIgnoreCase(tok, "Q")) {
                if (it.next()) |v| {
                    if (parseSignedScaled(v, 1000)) |q| q_milli = @intCast(std.math.clamp(q, 200, 16_000));
                }
            }
        }
        prof.bands[prof.band_count] = .{
            .kind = kind,
            .freq_hz = freq_hz,
            .q_milli = q_milli,
            .gain_tenth_db = gain_tenth_db,
            .enabled = true,
        };
        prof.band_count += 1;
    }
    return prof;
}

fn readSyncsafe32(b: *const [4]u8) usize {
    return (@as(usize, b[0] & 0x7F) << 21) |
        (@as(usize, b[1] & 0x7F) << 14) |
        (@as(usize, b[2] & 0x7F) << 7) |
        @as(usize, b[3] & 0x7F);
}

fn decodeId3AsciiSlice(raw: []const u8, encoding: u8, out: []u8) usize {
    if (encoding == 0 or encoding == 3) {
        const n = @min(raw.len, out.len);
        @memcpy(out[0..n], raw[0..n]);
        return n;
    }
    // UTF-16 (encoding 1 with BOM, or encoding 2 BE without BOM): extract ASCII code units cleanly.
    var pos: usize = 0;
    var little = false;
    if (encoding == 1 and raw.len >= 2) {
        if (raw[0] == 0xFF and raw[1] == 0xFE) {
            little = true;
            pos = 2;
        } else if (raw[0] == 0xFE and raw[1] == 0xFF) {
            little = false;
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

/// Parses ID3v2.3 / ID3v2.4 `TXXX` (`REPLAYGAIN_*`, `R128_*`) and `RVA2` ReplayGain frames.
pub fn parseId3v2ReplayGain(bytes: []const u8, tags: *dsp_pro.ReplayGainTags) void {
    if (bytes.len < 10 or !std.mem.eql(u8, bytes[0..3], "ID3")) return;
    const ver_major = bytes[3];
    if (ver_major != 3 and ver_major != 4) return;
    const flags = bytes[5];
    const tag_size = readSyncsafe32(bytes[6..10]);
    const end_pos = @min(bytes.len, 10 + tag_size);
    var pos: usize = 10;
    // Skip optional extended header
    if ((flags & 0x40) != 0 and end_pos - pos >= 4) {
        const ext_sz: usize = if (ver_major == 4)
            readSyncsafe32(bytes[pos..][0..4])
        else
            4 + @as(usize, std.mem.readInt(u32, bytes[pos..][0..4], .big));
        if (ext_sz > end_pos - pos) return;
        pos += ext_sz;
    }
    var frames_seen: u32 = 0;
    while (pos + 10 <= end_pos and frames_seen < 256) : (frames_seen += 1) {
        const fid = bytes[pos .. pos + 4];
        if (fid[0] == 0) break;
        const fsize: usize = if (ver_major == 4)
            readSyncsafe32(bytes[pos + 4 ..][0..4])
        else
            @as(usize, std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .big));
        pos += 10;
        if (fsize == 0 or fsize > end_pos - pos) break;
        const body = bytes[pos .. pos + fsize];
        pos += fsize;
        if (std.mem.eql(u8, fid, "TXXX") and body.len >= 3) {
            const enc = body[0];
            const rest = body[1..];
            var key_buf: [64]u8 = undefined;
            var val_buf: [64]u8 = undefined;
            var key_len: usize = 0;
            var val_len: usize = 0;
            if (enc == 0 or enc == 3) {
                const nul = std.mem.indexOfScalar(u8, rest, 0) orelse continue;
                key_len = decodeId3AsciiSlice(rest[0..nul], enc, &key_buf);
                const vraw = rest[nul + 1 ..];
                const vend = std.mem.indexOfScalar(u8, vraw, 0) orelse vraw.len;
                val_len = decodeId3AsciiSlice(vraw[0..vend], enc, &val_buf);
            } else {
                // Find double-null UTF-16 separator aligned to 2 bytes.
                var sep: ?usize = null;
                var scan: usize = 0;
                while (scan + 1 < rest.len) : (scan += 2) {
                    if (rest[scan] == 0 and rest[scan + 1] == 0) {
                        sep = scan;
                        break;
                    }
                }
                const sidx = sep orelse continue;
                key_len = decodeId3AsciiSlice(rest[0..sidx], enc, &key_buf);
                if (sidx + 2 < rest.len) {
                    val_len = decodeId3AsciiSlice(rest[sidx + 2 ..], enc, &val_buf);
                }
            }
            var entry_buf: [132]u8 = undefined;
            if (key_len > 0 and key_len + 1 + val_len <= entry_buf.len) {
                @memcpy(entry_buf[0..key_len], key_buf[0..key_len]);
                entry_buf[key_len] = '=';
                @memcpy(entry_buf[key_len + 1 ..][0..val_len], val_buf[0..val_len]);
                dsp_pro.parseReplayGainEntry(entry_buf[0 .. key_len + 1 + val_len], tags);
            }
        } else if (std.mem.eql(u8, fid, "RVA2") and body.len >= 6) {
            const nul = std.mem.indexOfScalar(u8, body, 0) orelse continue;
            const ident = body[0..nul];
            const is_album = std.ascii.eqlIgnoreCase(ident, "album");
            var rpos = nul + 1;
            while (rpos + 4 <= body.len) {
                const ch_type = body[rpos];
                const adj_q9: i16 = std.mem.readInt(i16, body[rpos + 1 ..][0..2], .big);
                const peak_bits = body[rpos + 3];
                const peak_bytes: usize = (@as(usize, peak_bits) + 7) / 8;
                rpos += 4;
                if (peak_bytes > body.len - rpos) break;
                if (ch_type == 1) {
                    // RVA2 gain is signed fixed-point 1/512 dB -> convert to centi-dB.
                    const centi: i16 = @intCast(std.math.clamp(@divTrunc(@as(i32, adj_q9) * 100, 512), -6_000, 6_000));
                    if (is_album) tags.album_gain_centi_db = centi else tags.track_gain_centi_db = centi;
                    if (peak_bits > 0 and peak_bytes <= 4) {
                        var pv: u32 = 0;
                        for (body[rpos .. rpos + peak_bytes]) |b| pv = (pv << 8) | b;
                        const peak_q16: u32 = if (peak_bits >= 16)
                            pv >> @as(u5, @intCast(@min(peak_bits - 16, 31)))
                        else
                            pv << @as(u5, @intCast(16 - peak_bits));
                        if (peak_q16 > 0) {
                            if (is_album) tags.album_peak_q16 = peak_q16 else tags.track_peak_q16 = peak_q16;
                        }
                    }
                }
                rpos += peak_bytes;
            }
        }
    }
}

/// Applies 10-band 1:1 ISO graphic EQ (or custom PEQ override) + automatic EQ headroom
/// preamp + ReplayGain tags/mode/preamp into `dsp_pro.DspProChain` without resetting state
/// on unchanged bands.
pub fn syncEqAndReplayGain(
    chain: *dsp_pro.DspProChain,
    eq_enabled: bool,
    eq_bands_half_db: [dsp_pro.eq_band_count]i8,
    rg_mode: dsp_pro.ReplayGainMode,
    daemon_rg_preamp_tenth_db: i16,
    ext_opt: ?AudioDspExtIpc,
    force_recompute: bool,
) void {
    const sr = chain.eq.sample_rate_hz;
    const default_specs = dsp_pro.ParametricEq.defaultSpecs();
    const use_peq = if (ext_opt) |e| e.eq_peq_override != 0 else false;
    chain.eq.enabled = eq_enabled;

    for (0..dsp_pro.eq_band_count) |i| {
        var spec = if (use_peq) ext_opt.?.peqBandSpec(i) else blk: {
            var s = default_specs[i];
            s.gain_tenth_db = @intCast(std.math.clamp(@as(i16, eq_bands_half_db[i]) * 5, -180, 180));
            break :blk s;
        };
        spec.enabled = eq_enabled and spec.kind != .bypass and (spec.freq_hz * 2 < sr);
        if (force_recompute or !std.meta.eql(chain.eq.specs[i], spec)) {
            chain.eq.setBand(i, spec) catch {
                spec.enabled = false;
                spec.gain_tenth_db = 0;
                chain.eq.setBand(i, spec) catch {};
            };
        }
    }

    const target_eq_preamp: i16 = if (!eq_enabled)
        0
    else if (ext_opt) |e|
        if (e.eq_preamp_tenth_db < 0 or e.eq_peq_override != 0)
            e.eq_preamp_tenth_db
        else
            chain.eq.computeAutoHeadroomPreampTenthDb()
    else
        chain.eq.computeAutoHeadroomPreampTenthDb();
    if (force_recompute or chain.eq.preamp_tenth_db != target_eq_preamp) {
        chain.eq.setPreampTenthDb(target_eq_preamp);
    }

    const target_rg_preamp: i16 = if (ext_opt) |e| e.rg_preamp_tenth_db else daemon_rg_preamp_tenth_db;
    const prevent_clip: bool = if (ext_opt) |e| (e.rg_flags & ExtRgFlags.prevent_clipping) != 0 else true;
    if (ext_opt) |e| {
        const next_tags = e.replayGainTags();
        if (force_recompute or !std.meta.eql(chain.replay_gain.tags, next_tags)) {
            chain.replay_gain.setTags(next_tags);
        }
    }
    if (force_recompute or
        rg_mode != chain.replay_gain.mode or
        target_rg_preamp != chain.replay_gain.preamp_tenth_db or
        prevent_clip != chain.replay_gain.prevent_clipping)
    {
        chain.replay_gain.configure(rg_mode, target_rg_preamp, prevent_clip);
    }
}

test "AudioDspExtIpc seqlock publish/read round-trips filter, THD, ReplayGain, and mic mute" {
    var slot: AudioDspExtIpc = .{};
    var cfg = AudioDspExtIpc{
        .eq_preamp_tenth_db = -45,
        .dac_filter = @backingInt(dsp_pro.DacFilterPreset.minimum_phase_slow),
        .thd_enabled = 1,
        .thd_c2_ch1 = 120,
        .thd_c2_ch2 = -80,
        .thd_c3_ch1 = 40,
        .thd_c3_ch2 = -30,
        .mic_muted = 1,
        .mic_active = 1,
        .rg_preamp_tenth_db = -25,
        .rg_track_id = 42,
    };
    cfg.setReplayGainTags(.{
        .track_gain_centi_db = -720,
        .album_gain_centi_db = -510,
        .track_peak_q16 = 60_000,
        .r128_track_gain_centi_db = -300,
    }, true);

    publishAudioDspExt(&slot, cfg);
    const got = readAudioDspExt(&slot) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(dsp_pro.DacFilterPreset.minimum_phase_slow, got.dacFilter());
    try std.testing.expectEqual(@as(i16, -45), got.eq_preamp_tenth_db);
    try std.testing.expectEqual(@as(i16, -25), got.rg_preamp_tenth_db);
    try std.testing.expectEqual(@as(u8, 1), got.mic_muted);
    try std.testing.expect(got.thdComp().enabled);
    try std.testing.expectEqual(@as(i16, 120), got.thdComp().c2_ch1);
    const rg = got.replayGainTags();
    try std.testing.expectEqual(@as(?i16, -720), rg.track_gain_centi_db);
    try std.testing.expectEqual(@as(?i16, -300), rg.r128_track_gain_centi_db);
}

test "parseAutoEqTxt parses EqualizerAPO PEQ profile cleanly" {
    const txt =
        \\Preamp: -6.2 dB
        \\Filter 1: ON LSC Fc 105 Hz Gain 5.5 dB Q 0.71
        \\Filter 2: ON PK Fc 1250 Hz Gain -2.3 dB Q 2.40
        \\Filter 3: OFF PK Fc 3000 Hz Gain 4.0 dB Q 1.00
        \\Filter 4: ON HSC Fc 10000 Hz Gain 1.5 dB Q 0.70
    ;
    const p = parseAutoEqTxt(txt);
    try std.testing.expectEqual(@as(i16, -62), p.preamp_tenth_db);
    try std.testing.expectEqual(@as(u8, 3), p.band_count);
    try std.testing.expectEqual(dsp_pro.EqFilterKind.low_shelf, p.bands[0].kind);
    try std.testing.expectEqual(@as(u32, 105), p.bands[0].freq_hz);
    try std.testing.expectEqual(@as(i16, 55), p.bands[0].gain_tenth_db);
    try std.testing.expectEqual(dsp_pro.EqFilterKind.peaking, p.bands[1].kind);
    try std.testing.expectEqual(@as(u16, 2400), p.bands[1].q_milli);
    try std.testing.expectEqual(dsp_pro.EqFilterKind.high_shelf, p.bands[2].kind);
}

test "parseId3v2ReplayGain decodes TXXX and RVA2 ReplayGain frames" {
    var buf: [160]u8 = @splat(0);
    var p: usize = 0;
    @memcpy(buf[0..3], "ID3");
    buf[3] = 3; // ID3v2.3
    buf[4] = 0;
    buf[5] = 0;
    p = 10;

    // Frame 1: TXXX REPLAYGAIN_TRACK_GAIN=-7.25 dB
    const txxx_body = "\x00REPLAYGAIN_TRACK_GAIN\x00-7.25 dB";
    @memcpy(buf[p..][0..4], "TXXX");
    std.mem.writeInt(u32, buf[p + 4 ..][0..4], txxx_body.len, .big);
    p += 10;
    @memcpy(buf[p..][0..txxx_body.len], txxx_body);
    p += txxx_body.len;

    // Frame 2: RVA2 album -4.0 dB (-2048 in Q9)
    const rva2_body = "album\x00\x01\xF8\x00\x10\x7F\xFF";
    @memcpy(buf[p..][0..4], "RVA2");
    std.mem.writeInt(u32, buf[p + 4 ..][0..4], rva2_body.len, .big);
    p += 10;
    @memcpy(buf[p..][0..rva2_body.len], rva2_body);
    p += rva2_body.len;

    const tag_len: u32 = @intCast(p - 10);
    buf[6] = @truncate((tag_len >> 21) & 0x7F);
    buf[7] = @truncate((tag_len >> 14) & 0x7F);
    buf[8] = @truncate((tag_len >> 7) & 0x7F);
    buf[9] = @truncate(tag_len & 0x7F);

    var tags = dsp_pro.ReplayGainTags{};
    parseId3v2ReplayGain(buf[0..p], &tags);
    try std.testing.expectEqual(@as(?i16, -725), tags.track_gain_centi_db);
    try std.testing.expectEqual(@as(?i16, -400), tags.album_gain_centi_db);
    try std.testing.expectEqual(@as(?u32, 0x7FFF), tags.album_peak_q16);
}
