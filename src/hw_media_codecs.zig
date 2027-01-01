//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming dispatch for DSD (DSF/DFF DoP & Native), MP4/M4A/M4B
//! (ALAC & AAC-LC / ADTS), and Ogg (Opus & Vorbis) decoders, plus CUE virtual
//! track end-frame enforcement for `src/hw_media_hooks.zig` (RA8FW-2351, RA8FW-2361).

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");
const board_controls = @import("hw_board_controls.zig");

pub const ActiveExtCodec = enum(u8) {
    none = 0,
    dsd = 1,
    m4a = 2,
    ogg = 3,
};

pub const ExtCodecState = struct {
    kind: ActiveExtCodec = .none,
    track_id: u32 = 0,
    sample_rate_hz: u32 = 48_000,
    channels: u8 = 2,
    bit_depth: u8 = 16,
    audio_format: u8 = 0, // 0=PCM, 1=DoP, 2=Native DSD
    dsd_rate_code: u8 = 0,
    cue_end_frame: u64 = 0,
    cue_start_frame: u64 = 0,

    pub fn reset(self: *ExtCodecState) void {
        self.* = .{};
    }

    pub fn setCueBounds(self: *ExtCodecState, sr: u32, start_ms: u32, end_ms: u32) void {
        if (end_ms > start_ms and sr > 0) {
            self.cue_start_frame = (@as(u64, start_ms) * @as(u64, sr)) / 1000;
            self.cue_end_frame = (@as(u64, end_ms) * @as(u64, sr)) / 1000;
        } else {
            self.cue_start_frame = 0;
            self.cue_end_frame = 0;
        }
    }

    pub fn hitCueEnd(self: *const ExtCodecState, frame_cursor: u64) bool {
        return self.cue_end_frame > 0 and frame_cursor >= self.cue_end_frame;
    }
};

var ext_state: ExtCodecState = .{};

pub fn statePtr() *ExtCodecState {
    return &ext_state;
}

var test_dsd_dec: ?*board.dsd_decoder.Decoder = null;
var test_m4a_dec: ?*board.m4a_decoder.Decoder = null;
var test_ogg_dec: ?*board.ogg_opus_decoder.Decoder = null;

pub fn setTestDecoders(
    dsd: ?*board.dsd_decoder.Decoder,
    m4a: ?*board.m4a_decoder.Decoder,
    ogg: ?*board.ogg_opus_decoder.Decoder,
) void {
    test_dsd_dec = dsd;
    test_m4a_dec = m4a;
    test_ogg_dec = ogg;
}

pub fn dsdDecoderPtr() ?*board.dsd_decoder.Decoder {
    return if (builtin.os.tag == .freestanding)
        @ptrFromInt(board_controls.sdram_dsd_dec_base)
    else if (builtin.is_test)
        test_dsd_dec
    else
        null;
}

pub fn m4aDecoderPtr() ?*board.m4a_decoder.Decoder {
    return if (builtin.os.tag == .freestanding)
        @ptrFromInt(board_controls.sdram_m4a_dec_base)
    else if (builtin.is_test)
        test_m4a_dec
    else
        null;
}

pub fn oggDecoderPtr() ?*board.ogg_opus_decoder.Decoder {
    return if (builtin.os.tag == .freestanding)
        @ptrFromInt(board_controls.sdram_ogg_dec_base)
    else if (builtin.is_test)
        test_ogg_dec
    else
        null;
}

noinline fn loadDsdExt(comptime DapMod: type, track_id: u32, bytes: []const u8, start_ms: u32, cue_end_ms: u32) ?DapMod.LoadedTrackInfo {
    const ddec = dsdDecoderPtr() orelse return null;
    ddec.initInPlace(bytes, null) catch return null;
    if (start_ms > 0) ddec.seekMs(start_ms);
    const info = &ddec.info;
    const mode = ddec.mode;
    const ring_sr = info.ringFrameRateHz(mode);
    const codec: DapMod.library.Codec = switch (info.rate) {
        .dsd64 => .dsd64,
        .dsd128 => .dsd128,
        .dsd256 => .dsd256,
        .dsd512 => .dsd512,
    };
    ext_state = .{
        .kind = .dsd,
        .track_id = track_id,
        .sample_rate_hz = ring_sr,
        .channels = info.channels,
        .bit_depth = if (mode == .dop) 24 else 32,
        .audio_format = @backingInt(mode),
        .dsd_rate_code = @backingInt(info.rate),
    };
    ext_state.setCueBounds(ring_sr, start_ms, cue_end_ms);
    return .{
        .track_id = track_id,
        .codec = codec,
        .sample_rate_hz = info.sample_rate_hz,
        .channels = info.channels,
        .bits_per_sample = 1,
        .duration_ms = info.durationMs(),
        .bitrate_kbps = info.bitrateKbps(),
        .total_bytes = bytes.len,
        .pcm_data_offset = info.data_offset,
        .pcm_data_len = info.data_len,
    };
}

noinline fn loadM4aExt(comptime DapMod: type, track_id: u32, bytes: []const u8, start_ms: u32, cue_end_ms: u32) ?DapMod.LoadedTrackInfo {
    const mdec = m4aDecoderPtr() orelse return null;
    mdec.initInPlace(bytes) catch return null;
    if (start_ms > 0) mdec.seekMs(start_ms);
    const info = &mdec.info;
    ext_state = .{
        .kind = .m4a,
        .track_id = track_id,
        .sample_rate_hz = info.sample_rate_hz,
        .channels = info.channels,
        .bit_depth = info.bits_per_sample,
        .audio_format = 0,
        .dsd_rate_code = 0,
    };
    ext_state.setCueBounds(info.sample_rate_hz, start_ms, cue_end_ms);
    return .{
        .track_id = track_id,
        .codec = if (info.codec == .alac) .alac else .aac,
        .sample_rate_hz = info.sample_rate_hz,
        .channels = info.channels,
        .bits_per_sample = info.bits_per_sample,
        .duration_ms = info.duration_ms,
        .bitrate_kbps = info.bitrateKbps(bytes.len),
        .total_bytes = bytes.len,
        .pcm_data_offset = info.mdat.offset,
        .pcm_data_len = info.mdat.len,
    };
}

noinline fn loadOggExt(comptime DapMod: type, track_id: u32, bytes: []const u8, start_ms: u32, cue_end_ms: u32) ?DapMod.LoadedTrackInfo {
    const odec = oggDecoderPtr() orelse return null;
    odec.initInPlace(bytes) catch return null;
    if (start_ms > 0) odec.seekMs(start_ms);
    const info = &odec.info;
    ext_state = .{
        .kind = .ogg,
        .track_id = track_id,
        .sample_rate_hz = info.sample_rate_hz,
        .channels = info.channels,
        .bit_depth = 16,
        .audio_format = 0,
        .dsd_rate_code = 0,
    };
    ext_state.setCueBounds(info.sample_rate_hz, start_ms, cue_end_ms);
    return .{
        .track_id = track_id,
        .codec = if (info.codec == .opus) .opus else .ogg,
        .sample_rate_hz = info.sample_rate_hz,
        .channels = info.channels,
        .bits_per_sample = 16,
        .duration_ms = info.durationMs(),
        .bitrate_kbps = info.bitrateKbps(bytes.len),
        .total_bytes = bytes.len,
        .pcm_data_offset = info.audio_page_offset,
        .pcm_data_len = bytes.len -| info.audio_page_offset,
    };
}

pub noinline fn tryLoadExtCodec(
    comptime DapMod: type,
    track_id: u32,
    bytes: []const u8,
    start_ms: u32,
    cue_end_ms: u32,
) ?DapMod.LoadedTrackInfo {
    ext_state.reset();
    if (board.dsd_decoder.isDsd(bytes)) return loadDsdExt(DapMod, track_id, bytes, start_ms, cue_end_ms);
    if (board.m4a_decoder.isM4aOrAac(bytes)) return loadM4aExt(DapMod, track_id, bytes, start_ms, cue_end_ms);
    if (board.ogg_opus_decoder.isOgg(bytes)) return loadOggExt(DapMod, track_id, bytes, start_ms, cue_end_ms);
    return null;
}

pub fn seekExtCodec(track_id: u32, position_ms: u32, frame_cursor: *u64) bool {
    if (ext_state.kind == .none or ext_state.track_id != track_id) return false;
    switch (ext_state.kind) {
        .dsd => if (dsdDecoderPtr()) |ddec| {
            ddec.seekMs(position_ms);
            frame_cursor.* = ddec.currentFrameCursor();
            return true;
        },
        .m4a => if (m4aDecoderPtr()) |mdec| {
            mdec.seekMs(position_ms);
            frame_cursor.* = mdec.samples_out;
            return true;
        },
        .ogg => if (oggDecoderPtr()) |odec| {
            odec.seekMs(position_ms);
            frame_cursor.* = odec.samples_out;
            return true;
        },
        .none => return false,
    }
    return false;
}

pub fn isExtActive() bool {
    return ext_state.kind != .none;
}

pub fn readExtBatch(
    out: []board.wav_parser.PcmFrameI32,
    loop_one: bool,
    frame_cursor: *u64,
) usize {
    if (ext_state.kind == .none or ext_state.hitCueEnd(frame_cursor.*)) return 0;
    const got: usize = switch (ext_state.kind) {
        .dsd => if (dsdDecoderPtr()) |ddec| ddec.readFramesI32(out) else 0,
        .m4a => if (m4aDecoderPtr()) |mdec| (mdec.readPcmFramesI32(out) catch 0) else 0,
        .ogg => if (oggDecoderPtr()) |odec| odec.readPcmFramesI32(out) else 0,
        .none => 0,
    };
    if (got == 0 and loop_one) {
        switch (ext_state.kind) {
            .dsd => if (dsdDecoderPtr()) |ddec| ddec.rewind(),
            .m4a => if (m4aDecoderPtr()) |mdec| mdec.rewind(),
            .ogg => if (oggDecoderPtr()) |odec| odec.rewind(),
            .none => {},
        }
        frame_cursor.* = 0;
        return 0;
    }
    frame_cursor.* +|= got;
    return got;
}

pub fn pumpExtCodecInto(
    ring: anytype,
    max_frames: usize,
    loop_one: bool,
    frame_cursor: *u64,
    streaming: *bool,
) bool {
    if (ext_state.kind == .none) return false;
    var frames_buf: [32]board.wav_parser.PcmFrameI32 = undefined;
    var sent: usize = 0;
    while (sent < max_frames and ring.freeWords() >= 2) {
        if (ext_state.hitCueEnd(frame_cursor.*)) {
            streaming.* = false;
            ring.stopStream();
            return true;
        }
        const free_frames: usize = ring.freeWords() / 2;
        const want = @min(frames_buf.len, @min(max_frames - sent, free_frames));
        if (want == 0) break;
        const got: usize = switch (ext_state.kind) {
            .dsd => if (dsdDecoderPtr()) |ddec| ddec.readFramesI32(frames_buf[0..want]) else 0,
            .m4a => if (m4aDecoderPtr()) |mdec| (mdec.readPcmFramesI32(frames_buf[0..want]) catch 0) else 0,
            .ogg => if (oggDecoderPtr()) |odec| odec.readPcmFramesI32(frames_buf[0..want]) else 0,
            .none => 0,
        };
        if (got == 0) {
            if (loop_one) {
                switch (ext_state.kind) {
                    .dsd => if (dsdDecoderPtr()) |ddec| ddec.rewind(),
                    .m4a => if (m4aDecoderPtr()) |mdec| mdec.rewind(),
                    .ogg => if (oggDecoderPtr()) |odec| odec.rewind(),
                    .none => {},
                }
                frame_cursor.* = 0;
                break;
            }
            streaming.* = false;
            ring.stopStream();
            return true;
        }
        for (frames_buf[0..got]) |fr| {
            if (!ring.writeStereoFrame(fr.left, fr.right)) break;
        }
        sent += got;
        frame_cursor.* +|= got;
    }
    return true;
}

test "ExtCodecState enforces virtual CUE end frame boundary cleanly" {
    var st = ExtCodecState{};
    st.setCueBounds(44_100, 10_000, 20_000);
    try std.testing.expectEqual(@as(u64, 441_000), st.cue_start_frame);
    try std.testing.expectEqual(@as(u64, 882_000), st.cue_end_frame);
    try std.testing.expect(!st.hitCueEnd(881_999));
    try std.testing.expect(st.hitCueEnd(882_000));
}
