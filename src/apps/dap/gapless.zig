//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Sample-accurate gapless playback coordinator for `DapApp`.
//! Wraps `board.audio_dsp_pro.GaplessQueue` so track pre-staging and
//! seamless track boundaries are driven by CPU1's exact played-sample
//! counter rather than unsynced CPU0 wall-clock ticks.

const std = @import("std");
const board = @import("board");
const library = @import("library.zig");

pub const audio_dsp_pro = board.audio_dsp_pro;
pub const TrackHandoff = audio_dsp_pro.TrackHandoff;
pub const GaplessQueue = audio_dsp_pro.GaplessQueue;
pub const SeamEvent = audio_dsp_pro.SeamEvent;

pub const PrestagedTrack = struct {
    track_id: u32 = 0,
    sample_rate_hz: u32 = 0,
    bit_depth: u8 = 0,
    channels: u8 = 0,
    duration_ms: u32 = 0,
    pcm_data_len: usize = 0,
};

pub fn resolveDurationMs(duration_ms: u32, pcm_data_len: usize, sample_rate_hz: u32, channels: u8, bits_per_sample: u8) u32 {
    return resolveDurationMsForCodec(.wav, duration_ms, pcm_data_len, sample_rate_hz, channels, bits_per_sample, 0);
}

/// Resolves duration safely per codec: never treats compressed FLAC/MP3/AAC/Opus/OGG
/// byte counts as raw uncompressed PCM (RA8FW-2365).
pub fn resolveDurationMsForCodec(
    codec: library.Codec,
    duration_ms: u32,
    pcm_data_len: usize,
    sample_rate_hz: u32,
    channels: u8,
    bits_per_sample: u8,
    bitrate_kbps: u32,
) u32 {
    if (duration_ms > 0) return duration_ms;
    if (codec == .wav or codec == .aiff) {
        if (pcm_data_len > 0 and sample_rate_hz > 0 and channels > 0 and bits_per_sample >= 8) {
            const bpf: u64 = @as(u64, channels) * (@as(u64, bits_per_sample) / 8);
            if (bpf > 0) {
                const frames = @as(u64, pcm_data_len) / bpf;
                return @intCast(@min((frames * 1000) / @as(u64, sample_rate_hz), std.math.maxInt(u32)));
            }
        }
        return 0;
    }
    if (codec.isDsd() and pcm_data_len > 0 and sample_rate_hz > 0 and channels > 0) {
        const bits: u64 = (@as(u64, pcm_data_len) / channels) * 8;
        return @intCast(@min((bits * 1000) / @as(u64, sample_rate_hz), std.math.maxInt(u32)));
    }
    if (bitrate_kbps > 0 and pcm_data_len > 0) {
        return @intCast(@min((@as(u64, pcm_data_len) * 8) / @as(u64, bitrate_kbps), std.math.maxInt(u32)));
    }
    return 0;
}

pub const GaplessController = struct {
    queue: GaplessQueue = .{},
    prestaged: ?PrestagedTrack = null,
    cpu1_clock_seeded: bool = false,
    last_cpu1_tx_frames: u32 = 0,
    sample_clock_active: bool = false,

    pub fn buildHandoff(
        track: *const library.TrackMeta,
        sample_rate_override: u32,
        bit_depth_override: u8,
        channels_override: u8,
        duration_ms_override: u32,
        pcm_data_len: usize,
    ) TrackHandoff {
        const sr: u32 = if (sample_rate_override > 0)
            sample_rate_override
        else if (track.sample_rate_hz > 0)
            track.sample_rate_hz
        else
            audio_dsp_pro.default_sample_rate_hz;
        const bps: u8 = if (bit_depth_override > 0)
            bit_depth_override
        else if (track.bit_depth > 0)
            track.bit_depth
        else
            16;
        const ch: u8 = if (channels_override > 0) channels_override else 2;
        const dur_ms: u32 = if (duration_ms_override > 0) duration_ms_override else track.duration_ms;

        var total_samples: u64 = 0;
        if (pcm_data_len > 0 and ch > 0 and bps >= 8) {
            const bpf: u64 = @as(u64, ch) * (@as(u64, bps) / 8);
            if (bpf > 0) total_samples = @as(u64, pcm_data_len) / bpf;
        }
        if (total_samples == 0 and dur_ms > 0) {
            total_samples = (@as(u64, dur_ms) * @as(u64, sr)) / 1000;
        }
        return .{
            .track_id = track.id,
            .sample_rate_hz = sr,
            .bit_depth = bps,
            .channels = ch,
            .total_samples = total_samples,
        };
    }

    pub fn startTrack(
        self: *GaplessController,
        current: TrackHandoff,
        next_opt: ?TrackHandoff,
        start_pos_ms: u32,
    ) void {
        self.queue.prebuffer_threshold_samples = @max(current.sample_rate_hz * 2, 48_000);
        self.queue.startTrack(current);
        if (start_pos_ms > 0 and current.sample_rate_hz > 0) {
            const start_samples = (@as(u64, start_pos_ms) * @as(u64, current.sample_rate_hz)) / 1000;
            self.queue.samples_played = @min(start_samples, current.playableSamples());
        }
        if (next_opt) |nxt| {
            self.queue.queueNext(nxt);
        } else {
            self.queue.clearNext();
        }
        if (self.prestaged) |ps| {
            if (next_opt == null or ps.track_id != next_opt.?.track_id) {
                self.prestaged = null;
            } else {
                self.queue.markNextPrebuffered();
            }
        }
    }

    pub fn updateNext(self: *GaplessController, next_opt: ?TrackHandoff) void {
        if (next_opt) |nxt| {
            const already_staged = if (self.prestaged) |ps| ps.track_id == nxt.track_id else false;
            self.queue.queueNext(nxt);
            if (already_staged) {
                self.queue.markNextPrebuffered();
            } else {
                self.prestaged = null;
            }
        } else {
            self.queue.clearNext();
            self.prestaged = null;
        }
    }

    pub fn markPrestaged(self: *GaplessController, ps: PrestagedTrack) void {
        self.prestaged = ps;
        if (self.queue.next) |*nxt| {
            if (nxt.track_id == ps.track_id) {
                if (ps.sample_rate_hz > 0) nxt.sample_rate_hz = ps.sample_rate_hz;
                if (ps.bit_depth > 0) nxt.bit_depth = ps.bit_depth;
                if (ps.channels > 0) nxt.channels = ps.channels;
                if (ps.pcm_data_len > 0 and nxt.channels > 0 and nxt.bit_depth >= 8) {
                    const bpf: u64 = @as(u64, nxt.channels) * (@as(u64, nxt.bit_depth) / 8);
                    if (bpf > 0) nxt.total_samples = @as(u64, ps.pcm_data_len) / bpf;
                } else if (ps.duration_ms > 0) {
                    nxt.total_samples = (@as(u64, ps.duration_ms) * @as(u64, nxt.sample_rate_hz)) / 1000;
                }
                self.queue.markNextPrebuffered();
            }
        }
    }

    pub fn seekMs(self: *GaplessController, position_ms: u32) void {
        const cur = self.queue.current orelse return;
        const sr: u64 = if (cur.sample_rate_hz > 0) cur.sample_rate_hz else audio_dsp_pro.default_sample_rate_hz;
        const target = (@as(u64, position_ms) * sr) / 1000;
        self.queue.samples_played = @min(target, cur.playableSamples());
    }

    pub fn resetClock(self: *GaplessController) void {
        self.cpu1_clock_seeded = false;
        self.sample_clock_active = false;
    }

    pub fn advanceCpu1Frames(self: *GaplessController, total_tx_frames: u32, is_playing: bool) SeamEvent {
        if (!self.cpu1_clock_seeded) {
            self.cpu1_clock_seeded = true;
            self.last_cpu1_tx_frames = total_tx_frames;
            return .none;
        }
        const delta = total_tx_frames -% self.last_cpu1_tx_frames;
        self.last_cpu1_tx_frames = total_tx_frames;
        if (delta == 0 or !is_playing) return .none;
        self.sample_clock_active = true;
        return self.queue.advanceSamples(delta);
    }

    pub fn advanceFallbackMs(self: *GaplessController, dt_ms: u32) SeamEvent {
        if (dt_ms == 0) return .none;
        const cur = self.queue.current orelse return .none;
        if (cur.total_samples == 0) return .none;
        const sr: u64 = if (cur.sample_rate_hz > 0) cur.sample_rate_hz else audio_dsp_pro.default_sample_rate_hz;
        const frames: u32 = @intCast(@min((@as(u64, dt_ms) * sr) / 1000, std.math.maxInt(u32)));
        if (frames == 0) return .none;
        return self.queue.advanceSamples(frames);
    }

    pub fn positionMs(self: *const GaplessController) u32 {
        const cur = self.queue.current orelse return 0;
        const sr: u64 = if (cur.sample_rate_hz > 0) cur.sample_rate_hz else audio_dsp_pro.default_sample_rate_hz;
        return @intCast(@min((self.queue.samples_played * 1000) / sr, std.math.maxInt(u32)));
    }

    pub fn isFormatMatched(self: *const GaplessController, sr: u32, bps: u8, ch: u8) bool {
        const cur = self.queue.current orelse return false;
        const eff_sr = if (sr > 0) sr else audio_dsp_pro.default_sample_rate_hz;
        const eff_bps = if (bps > 0) bps else 16;
        const eff_ch = if (ch > 0) ch else 2;
        return cur.sample_rate_hz == eff_sr and cur.bit_depth == eff_bps and cur.channels == eff_ch;
    }

    pub fn prestageFromHook(self: *GaplessController, nt: *const library.TrackMeta, hook_opt: anytype) bool {
        if (self.prestaged) |ps| {
            if (ps.track_id == nt.id) return false;
        }
        if (hook_opt) |hook| {
            if (hook.preload_next_fn) |pre_fn| {
                const info = pre_fn(hook.ctx, nt) catch return false;
                self.markPrestaged(.{
                    .track_id = nt.id,
                    .sample_rate_hz = info.sample_rate_hz,
                    .bit_depth = info.bits_per_sample,
                    .channels = info.channels,
                    .duration_ms = info.duration_ms,
                    .pcm_data_len = info.pcm_data_len,
                });
                return true;
            }
        }
        self.markPrestaged(.{
            .track_id = nt.id,
            .sample_rate_hz = nt.sample_rate_hz,
            .bit_depth = nt.bit_depth,
            .channels = 2,
            .duration_ms = nt.duration_ms,
        });
        return true;
    }

    pub fn consumePrestaged(self: *GaplessController, track_id: u32) ?PrestagedTrack {
        const ps = self.prestaged orelse return null;
        if (ps.track_id != track_id) return null;
        self.prestaged = null;
        return ps;
    }
};

test "GaplessController prebuffers before EOF and crosses seam on CPU1 sample clock" {
    var ctrl: GaplessController = .{};
    const t1 = TrackHandoff{
        .track_id = 10,
        .sample_rate_hz = 48_000,
        .bit_depth = 24,
        .channels = 2,
        .total_samples = 144_000, // 3.0 s
    };
    const t2 = TrackHandoff{
        .track_id = 11,
        .sample_rate_hz = 48_000,
        .bit_depth = 24,
        .channels = 2,
        .total_samples = 96_000, // 2.0 s
    };
    ctrl.startTrack(t1, t2, 0);
    try std.testing.expectEqual(SeamEvent.none, ctrl.advanceCpu1Frames(1000, true));
    // Play 1.5 s (72_000 samples) -> 1.5 s remaining <= 2.0 s threshold -> prebuffer trigger!
    const ev1 = ctrl.advanceCpu1Frames(73_000, true);
    try std.testing.expectEqual(SeamEvent{ .prebuffer_trigger = 11 }, ev1);
    ctrl.markPrestaged(.{
        .track_id = 11,
        .sample_rate_hz = 48_000,
        .bit_depth = 24,
        .channels = 2,
        .duration_ms = 2000,
    });
    try std.testing.expect(ctrl.isFormatMatched(48_000, 24, 2));
    // Advance remaining 72_000 + 240 samples -> exact seam crossed with 240 carry samples!
    const ev2 = ctrl.advanceCpu1Frames(145_240, true);
    switch (ev2) {
        .seam_crossed => |s| {
            try std.testing.expectEqual(@as(u32, 10), s.previous_track_id);
            try std.testing.expectEqual(@as(u32, 11), s.next_track_id);
            try std.testing.expect(!s.sample_rate_changed);
            try std.testing.expectEqual(@as(u64, 240), s.carry_samples);
        },
        else => return error.ExpectedSeamCrossed,
    }
    try std.testing.expectEqual(@as(u32, 5), ctrl.positionMs());
}
