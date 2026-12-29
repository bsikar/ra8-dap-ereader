//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Reader, DAP (WAV -> PcmStagingRing), and Camera Gallery SD hooks
//! for `src/hw_services.zig`.

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");

/// Reader/DAP/Gallery scratch lives in `SDRAM_APP_ASSETS_CACHE` (`0x69C0_0000`, 36 MiB) so it
/// never aliases the 12 MP `VIN0` frame buffers in `SDRAM_CAMERA_CAPTURE` (`0x6840_0000..0x6940_0000`).
const assets_cache = board.linker_contract.sdram_app_assets_cache;
pub const sdram_epub_scratch_base: usize = assets_cache.base;
pub const sdram_epub_scratch_size: usize = 2 * 1024 * 1024;
pub const sdram_wav_scratch_base: usize = sdram_epub_scratch_base + sdram_epub_scratch_size;
pub const sdram_wav_scratch_size: usize = 2 * 1024 * 1024;
pub const sdram_cam_viewer_scratch_base: usize = sdram_wav_scratch_base + sdram_wav_scratch_size;
pub const sdram_cam_viewer_scratch_size: usize = 256 * 1024;
pub const sdram_flac_planar_base: usize = sdram_cam_viewer_scratch_base + sdram_cam_viewer_scratch_size;
pub const sdram_flac_planar_size: usize = 512 * 1024;
pub const cam_thumb_slot_bytes: usize = 64 * 1024;
pub const max_reload_thumbs: usize = 8;
pub const sdram_cam_thumb_base: usize = sdram_flac_planar_base + sdram_flac_planar_size;
pub const sdram_cam_thumb_size: usize = max_reload_thumbs * cam_thumb_slot_bytes;
pub const sdram_mp3_dec_base: usize = sdram_cam_thumb_base + sdram_cam_thumb_size;
pub const sdram_mp3_dec_size: usize = 64 * 1024;
pub const sdram_cue_sheet_base: usize = sdram_mp3_dec_base + sdram_mp3_dec_size;
pub const sdram_cue_sheet_size: usize = 32 * 1024;
pub const sdram_rec_wav_base: usize = sdram_cue_sheet_base + sdram_cue_sheet_size;
pub const sdram_rec_wav_size: usize = 256 * 1024;
pub const sdram_cam_jpeg_scratch_base: usize = sdram_rec_wav_base + sdram_rec_wav_size;
pub const sdram_cam_jpeg_scratch_size: usize = 128 * 1024;
/// First free byte of `SDRAM_APP_ASSETS_CACHE` after the media scratch windows (Wave C hooks start here).
pub const sdram_media_scratch_end: usize = sdram_cam_jpeg_scratch_base + sdram_cam_jpeg_scratch_size;

comptime {
    const cam = board.linker_contract.sdram_camera_capture;
    if (sdram_media_scratch_end > assets_cache.base + assets_cache.size)
        @compileError("media scratch overflows SDRAM_APP_ASSETS_CACHE");
    if (sdram_epub_scratch_base < cam.base + cam.size or sdram_cam_thumb_base < cam.base + cam.size)
        @compileError("media scratch must not alias SDRAM_CAMERA_CAPTURE");
    if (@sizeOf(board.mp3_decoder.Decoder) > sdram_mp3_dec_size)
        @compileError("mp3_decoder.Decoder exceeds SDRAM window");
    if (@sizeOf(board.aiff_cue_parser.CueSheet) > sdram_cue_sheet_size)
        @compileError("aiff_cue_parser.CueSheet exceeds SDRAM window");
}

pub const MicRecordError = error{
    NotRecording,
    NoRxPcmSamples,
    BufferTooSmall,
    SdNotMounted,
    WriteFailed,
};

/// Finalizes a `WavClipWriter` into `buf` only when live RX PCM frames were appended.
/// Refuses to emit a header-only 44-byte `0`-sample WAV (`error.NoRxPcmSamples`).
pub fn finalizeMicWavSlice(
    writer: *board.dap_extras.WavClipWriter,
    buf: []u8,
    written_bytes: usize,
) MicRecordError![]const u8 {
    if (writer.data_bytes_written == 0) return error.NoRxPcmSamples;
    if (buf.len <= board.dap_extras.wav_header_size) return error.BufferTooSmall;
    var sink = board.dap_extras.SliceSink{
        .buf = buf,
        .high_water = @min(written_bytes, buf.len),
    };
    const stats = writer.finalize(sink.sink()) catch return error.WriteFailed;
    if (stats.data_bytes == 0 or stats.frames_written == 0) return error.NoRxPcmSamples;
    return sink.written();
}

pub const MusicFileRef = struct {
    track_id: u32 = 0,
    name_buf: [64]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn name(self: *const MusicFileRef) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub fn epubScratchBuf() []u8 {
    if (builtin.os.tag == .freestanding) {
        const p: [*]u8 = @ptrFromInt(sdram_epub_scratch_base);
        return p[0..sdram_epub_scratch_size];
    }
    return &.{};
}

pub fn wavScratchBuf() []u8 {
    if (builtin.os.tag == .freestanding) {
        const p: [*]u8 = @ptrFromInt(sdram_wav_scratch_base);
        return p[0..sdram_wav_scratch_size];
    }
    return &.{};
}

pub fn camViewerScratchBuf() ?[]u8 {
    if (builtin.os.tag == .freestanding) {
        const p: [*]u8 = @ptrFromInt(sdram_cam_viewer_scratch_base);
        return p[0..sdram_cam_viewer_scratch_size];
    }
    return null;
}

pub fn flacPlanarBuf() []i32 {
    if (builtin.os.tag == .freestanding) {
        const p: [*]i32 = @ptrFromInt(sdram_flac_planar_base);
        return p[0 .. sdram_flac_planar_size / @sizeOf(i32)];
    }
    return &.{};
}

var test_mp3_dec_ptr: ?*board.mp3_decoder.Decoder = null;

pub fn mp3DecoderPtr() ?*board.mp3_decoder.Decoder {
    if (builtin.os.tag == .freestanding) return @ptrFromInt(sdram_mp3_dec_base);
    if (builtin.is_test) return test_mp3_dec_ptr;
    return null;
}

pub fn cueSheetPtr() ?*board.aiff_cue_parser.CueSheet {
    if (builtin.os.tag == .freestanding) return @ptrFromInt(sdram_cue_sheet_base);
    return null;
}

pub fn recWavBuf() []u8 {
    if (builtin.os.tag == .freestanding) {
        const p: [*]u8 = @ptrFromInt(sdram_rec_wav_base);
        return p[0..sdram_rec_wav_size];
    }
    return &.{};
}

pub fn camJpegScratchBuf() []u8 {
    if (builtin.os.tag == .freestanding) {
        const p: [*]u8 = @ptrFromInt(sdram_cam_jpeg_scratch_base);
        return p[0..sdram_cam_jpeg_scratch_size];
    }
    return &.{};
}

/// Convert an RGGB Bayer RAW8 sensor frame (or grayscale host PGM) into a
/// smooth BT.601 grayscale E-Ink viewfinder preview without Bayer mosaic aliasing.
pub fn bayerRggb8ToPreviewLuma(
    raw: []const u8,
    src_w: u16,
    src_h: u16,
    dst: []u8,
    dst_w: u16,
    dst_h: u16,
) void {
    const sw: usize = src_w;
    const sh: usize = src_h;
    const dw: usize = dst_w;
    const dh: usize = dst_h;
    if (sw < 2 or sh < 2 or dw == 0 or dh == 0) return;
    if (raw.len < sw * sh or dst.len < dw * dh) return;
    const qw: usize = sw / 2;
    const qh: usize = sh / 2;
    for (0..dh) |dy| {
        const sy0: usize = ((dy * qh) / dh) * 2;
        const row0 = sy0 * sw;
        const row1 = (sy0 + 1) * sw;
        const dst_row = dy * dw;
        for (0..dw) |dx| {
            const sx0: usize = ((dx * qw) / dw) * 2;
            const r: u32 = raw[row0 + sx0];
            const gr: u32 = raw[row0 + sx0 + 1];
            const gb: u32 = raw[row1 + sx0];
            const b: u32 = raw[row1 + sx0 + 1];
            const g: u32 = (gr + gb + 1) >> 1;
            dst[dst_row + dx] = @intCast((77 * r + 150 * g + 29 * b) >> 8);
        }
    }
}

pub fn deterministicTrackId(name: []const u8) u32 {
    var h: u32 = 0x811c_9dc5;
    for (name) |b| {
        h ^= std.ascii.toLower(b);
        h *%= 0x0100_0193;
    }
    return if (h == 0) 1 else h;
}

pub fn endsWithIgnoreCase(hay: []const u8, suffix: []const u8) bool {
    if (hay.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(hay[hay.len - suffix.len ..], suffix);
}

pub fn parseImgId(name: []const u8) ?u32 {
    if (name.len < 8) return null;
    if (!std.ascii.eqlIgnoreCase(name[0..4], "IMG_")) return null;
    var val: u32 = 0;
    var digits: usize = 0;
    for (name[4..]) |ch| {
        if (ch < '0' or ch > '9') break;
        const prod = std.math.mul(u32, val, 10) catch return null;
        val = std.math.add(u32, prod, ch - '0') catch return null;
        digits += 1;
    }
    return if (digits > 0) val else null;
}

/// Overflow-safe byte-to-KiB ceiling conversion (`>= 1 KiB`, safe up to `maxInt(u32)`).
pub fn bytesToKbCeil(bytes: u32) u32 {
    const kb: u32 = @intCast((@as(u64, bytes) + 1023) / 1024);
    return @max(@as(u32, 1), kb);
}

/// Direct buffer path join (`"<dir>/<file>"`) avoiding `std.fmt.bufPrint` MRAM bloat.
pub fn joinDirAndFile(out: []u8, dir: []const u8, file: []const u8) ?[]const u8 {
    const total = std.math.add(usize, dir.len, 1 + file.len) catch return null;
    if (total > out.len) return null;
    @memcpy(out[0..dir.len], dir);
    out[dir.len] = '/';
    @memcpy(out[dir.len + 1 .. total], file);
    return out[0..total];
}

pub fn MediaHooks(
    comptime Owner: type,
    comptime CameraMod: type,
    comptime DapMod: type,
    comptime ReaderMod: type,
) type {
    return struct {
        pub noinline fn readerLoadBook(raw: ?*anyopaque, path: []const u8, dst: []u8) anyerror!usize {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            if (!self.sd_svc.isMounted()) return error.NotMounted;
            self.rebindIoPtrs();
            if (std.mem.startsWith(u8, path, board.sd_storage.dir_books ++ "/")) {
                const fname = path[board.sd_storage.dir_books.len + 1 ..];
                return self.sd_svc.readFileToBuf(board.sd_storage.dir_books, fname, dst);
            }
            return self.sd_svc.readFile(path, dst);
        }

        pub noinline fn readerStateChanged(raw: ?*anyopaque, app: *const ReaderMod.ReaderApp) void {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return));
            if (!self.sd_svc.isMounted()) return;
            self.rebindIoPtrs();
            var rec = board.sd_storage.ReaderStateRecord{
                .book_id_64 = app.ctrl.engine.book_id,
                .chapter_index = app.ctrl.engine.current_chapter,
                .page_index = @intCast(@min(app.ctrl.engine.current_page, std.math.maxInt(u16))),
            };
            if (app.activeBookPath()) |p| rec.setActivePath(p);
            self.sd_svc.saveReaderState(&rec) catch return;
            self.sd_saves_count +|= 1;
            if (self.settings_app_ptr) |sapp| self.applySettingsStorage(sapp);
        }

        pub fn pumpWavFrames(self: *Owner, max_frames: usize) void {
            if (builtin.os.tag != .freestanding or !self.wav_streaming) return;
            pumpWavFramesInto(self, DapMod.PcmStagingRing.hardware(), wavScratchBuf(), max_frames);
        }

        pub fn pumpWavFramesInto(
            self: *Owner,
            ring: DapMod.PcmStagingRing,
            wav_buf: []const u8,
            max_frames: usize,
        ) void {
            if (!self.wav_streaming) return;
            if (self.flac_dec) |*dec| {
                var sent: usize = 0;
                var rewound_since_frame = false;
                var frames_buf: [32]board.flac_decoder.PcmFrameI32 = undefined;
                while (sent < max_frames and ring.freeWords() >= 2) {
                    const free_frames: usize = ring.freeWords() / 2;
                    const want = @min(frames_buf.len, @min(max_frames - sent, free_frames));
                    if (want == 0) break;
                    const got = dec.readPcmFramesI32(frames_buf[0..want]) catch {
                        self.wav_streaming = false;
                        ring.stopStream();
                        break;
                    };
                    if (got == 0) {
                        const loop_ok = if (self.dap_app_ptr) |dapp| dapp.repeat == .one else false;
                        if (loop_ok and !rewound_since_frame) {
                            dec.rewind();
                            self.wav_frame_cursor = 0;
                            rewound_since_frame = true;
                            continue;
                        }
                        self.wav_streaming = false;
                        ring.stopStream();
                        break;
                    }
                    rewound_since_frame = false;
                    for (frames_buf[0..got]) |fr| {
                        if (!ring.writeStereoFrame(fr.left, fr.right)) break;
                    }
                    sent += got;
                    self.wav_frame_cursor = dec.samples_out;
                }
                return;
            }
            if (self.mp3_active) {
                const mdec = mp3DecoderPtr() orelse return;
                var sent: usize = 0;
                var rewound_since_frame = false;
                var frames_buf: [32]board.mp3_decoder.PcmFrameI32 = undefined;
                while (sent < max_frames and ring.freeWords() >= 2) {
                    const free_frames: usize = ring.freeWords() / 2;
                    const want = @min(frames_buf.len, @min(max_frames - sent, free_frames));
                    if (want == 0) break;
                    const got = mdec.readPcmFramesI32(frames_buf[0..want]) catch {
                        self.wav_streaming = false;
                        self.mp3_active = false;
                        ring.stopStream();
                        break;
                    };
                    if (got == 0) {
                        const loop_ok = if (self.dap_app_ptr) |dapp| dapp.repeat == .one else false;
                        if (loop_ok and !rewound_since_frame) {
                            mdec.rewind();
                            self.wav_frame_cursor = 0;
                            rewound_since_frame = true;
                            continue;
                        }
                        self.wav_streaming = false;
                        self.mp3_active = false;
                        ring.stopStream();
                        break;
                    }
                    rewound_since_frame = false;
                    for (frames_buf[0..got]) |fr| {
                        if (!ring.writeStereoFrame(fr.left, fr.right)) break;
                    }
                    sent += got;
                    self.wav_frame_cursor +|= got;
                }
                return;
            }
            if (self.aiff_info) |ainfo| {
                if (self.wav_loaded_len == 0 or self.wav_loaded_len > wav_buf.len) return;
                const file_bytes = wav_buf[0..self.wav_loaded_len];
                const total_frames = ainfo.frameCount();
                if (total_frames == 0) return;
                var sent: usize = 0;
                while (sent < max_frames and ring.freeWords() >= 2) : (sent += 1) {
                    if (self.wav_frame_cursor >= total_frames) {
                        const loop_ok = if (self.dap_app_ptr) |dapp| dapp.repeat == .one else false;
                        if (loop_ok) {
                            self.wav_frame_cursor = 0;
                        } else {
                            self.wav_streaming = false;
                            ring.stopStream();
                            break;
                        }
                    }
                    const fr = board.aiff_cue_parser.readPcmFrameI32(ainfo, file_bytes, @intCast(self.wav_frame_cursor)) orelse {
                        self.wav_streaming = false;
                        ring.stopStream();
                        break;
                    };
                    if (!ring.writeStereoFrame(fr.left, fr.right)) break;
                    self.wav_frame_cursor += 1;
                }
                return;
            }
            const info = self.wav_info orelse return;
            if (self.wav_loaded_len == 0 or self.wav_loaded_len > wav_buf.len) return;
            const file_bytes = wav_buf[0..self.wav_loaded_len];
            const total_frames = info.frameCount();
            if (total_frames == 0) return;

            var sent: usize = 0;
            while (sent < max_frames and ring.freeWords() >= 2) : (sent += 1) {
                if (self.wav_frame_cursor >= total_frames) {
                    const loop_ok = if (self.dap_app_ptr) |dapp| dapp.repeat == .one else false;
                    if (loop_ok) {
                        self.wav_frame_cursor = 0;
                    } else {
                        self.wav_streaming = false;
                        ring.stopStream();
                        break;
                    }
                }
                const fr = board.wav_parser.readPcmFrameI32(info, file_bytes, @intCast(self.wav_frame_cursor)) orelse {
                    self.wav_streaming = false;
                    ring.stopStream();
                    break;
                };
                if (!ring.writeStereoFrame(fr.left, fr.right)) break;
                self.wav_frame_cursor += 1;
            }
        }

        pub fn dapLoadTrack(
            raw: ?*anyopaque,
            track: *const DapMod.library.TrackMeta,
            start_ms: u32,
        ) DapMod.TrackLoadError!DapMod.LoadedTrackInfo {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return error.LoaderUnavailable));
            if (!self.sd_svc.isMounted()) return error.SdNotMounted;
            const fname = self.findMusicFile(track.id) orelse return error.TrackNotFound;
            const dst = wavScratchBuf();
            if (dst.len == 0) return error.BufferTooSmall;

            self.rebindIoPtrs();
            const n = self.sd_svc.readFileToBuf(board.sd_storage.dir_music, fname, dst) catch |err| switch (err) {
                error.CardNotPresent, error.NotMounted, error.HotEjectLatched => return error.SdNotMounted,
                error.NotFound => return error.TrackNotFound,
                error.BufferTooSmall => return error.BufferTooSmall,
                else => return error.IoFailed,
            };

            if (board.flac_decoder.isFlac(dst[0..n])) {
                var dec = board.flac_decoder.Decoder.init(
                    dst[0..n],
                    flacPlanarBuf(),
                    .{ .verify_md5 = false, .conceal_errors = true },
                ) catch |err| switch (err) {
                    error.BufferTooSmall => return error.BufferTooSmall,
                    else => return error.UnsupportedFormat,
                };
                const si = dec.info.stream;
                if (start_ms > 0) {
                    const target_sample = (@as(u64, start_ms) * @as(u64, si.sample_rate_hz)) / 1000;
                    dec.seekToSample(target_sample) catch {};
                }
                self.wav_track_id = track.id;
                self.wav_loaded_len = n;
                self.wav_info = null;
                self.aiff_info = null;
                self.mp3_active = false;
                self.flac_dec = dec;
                self.wav_frame_cursor = dec.samples_out;
                self.wav_streaming = true;

                if (builtin.os.tag == .freestanding) {
                    const ring = DapMod.PcmStagingRing.hardware();
                    ring.beginTrack(track.id, si.sample_rate_hz, si.bits_per_sample, si.channels);
                    pumpWavFrames(self, 512);
                }
                return .{
                    .track_id = track.id,
                    .codec = .flac,
                    .sample_rate_hz = si.sample_rate_hz,
                    .channels = si.channels,
                    .bits_per_sample = si.bits_per_sample,
                    .duration_ms = dec.info.durationMs(),
                    .total_bytes = n,
                    .pcm_data_offset = dec.info.audio_offset,
                    .pcm_data_len = n -| dec.info.audio_offset,
                };
            }

            if (board.aiff_cue_parser.parseAiffHeader(dst[0..n])) |ainfo| {
                self.wav_track_id = track.id;
                self.wav_loaded_len = n;
                self.wav_info = null;
                self.flac_dec = null;
                self.mp3_active = false;
                self.aiff_info = ainfo;
                self.wav_frame_cursor = @intCast(@min(
                    (@as(u64, start_ms) * @as(u64, ainfo.sample_rate_hz)) / 1000,
                    ainfo.frameCount(),
                ));
                self.wav_streaming = true;
                if (builtin.os.tag == .freestanding) {
                    const ring = DapMod.PcmStagingRing.hardware();
                    ring.beginTrack(track.id, ainfo.sample_rate_hz, @intCast(ainfo.sample_size), @intCast(ainfo.channels));
                    pumpWavFrames(self, 512);
                }
                return .{
                    .track_id = track.id,
                    .codec = .aiff,
                    .sample_rate_hz = ainfo.sample_rate_hz,
                    .channels = @intCast(ainfo.channels),
                    .bits_per_sample = @intCast(ainfo.sample_size),
                    .duration_ms = ainfo.durationMs(),
                    .total_bytes = n,
                    .pcm_data_offset = ainfo.data_offset,
                    .pcm_data_len = ainfo.data_len,
                };
            } else |_| {}

            if (endsWithIgnoreCase(fname, ".MP3")) {
                const minfo = board.mp3_decoder.parseMp3Header(dst[0..n]) catch return error.UnsupportedFormat;
                if (mp3DecoderPtr()) |mdec| {
                    mdec.initInPlace(minfo, dst[0..n], .{ .conceal_errors = true });
                    if (start_ms > 0) mdec.seekMs(start_ms) catch {};
                    self.mp3_active = true;
                } else {
                    self.mp3_active = false;
                }
                self.wav_track_id = track.id;
                self.wav_loaded_len = n;
                self.wav_info = null;
                self.flac_dec = null;
                self.aiff_info = null;
                self.wav_frame_cursor = 0;
                self.wav_streaming = self.mp3_active;
                if (builtin.os.tag == .freestanding and self.mp3_active) {
                    const ring = DapMod.PcmStagingRing.hardware();
                    ring.beginTrack(track.id, minfo.sampleRateHz(), 16, minfo.channels());
                    pumpWavFrames(self, 512);
                }
                return .{
                    .track_id = track.id,
                    .codec = .mp3,
                    .sample_rate_hz = minfo.sampleRateHz(),
                    .channels = minfo.channels(),
                    .bits_per_sample = 16,
                    .duration_ms = minfo.durationMs(),
                    .total_bytes = n,
                    .pcm_data_offset = minfo.audio_offset,
                    .pcm_data_len = minfo.audioBytes(),
                };
            }

            const info = board.wav_parser.parseWavHeader(dst[0..n]) catch return error.UnsupportedFormat;

            self.wav_track_id = track.id;
            self.wav_loaded_len = n;
            self.wav_info = info;
            self.flac_dec = null;
            self.aiff_info = null;
            self.mp3_active = false;
            self.wav_frame_cursor = @intCast(@min(
                (@as(u64, start_ms) * @as(u64, info.sample_rate_hz)) / 1000,
                info.frameCount(),
            ));
            self.wav_streaming = true;

            if (builtin.os.tag == .freestanding) {
                const ring = DapMod.PcmStagingRing.hardware();
                ring.beginTrack(track.id, info.sample_rate_hz, @intCast(info.bits_per_sample), @intCast(info.channels));
                pumpWavFrames(self, 512);
            }
            return .{
                .track_id = track.id,
                .codec = .wav,
                .sample_rate_hz = info.sample_rate_hz,
                .channels = @intCast(info.channels),
                .bits_per_sample = @intCast(info.bits_per_sample),
                .duration_ms = info.durationMs(),
                .total_bytes = n,
                .pcm_data_offset = info.data_offset,
                .pcm_data_len = info.data_len,
            };
        }

        pub fn dapStreamTrackChunk(
            raw: ?*anyopaque,
            track_id: u32,
            byte_offset: usize,
            dst: []u8,
        ) DapMod.TrackLoadError!usize {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return error.LoaderUnavailable));
            if (track_id != self.wav_track_id or self.wav_loaded_len == 0) return error.TrackNotFound;
            const wav_buf = wavScratchBuf();
            if (byte_offset >= self.wav_loaded_len or self.wav_loaded_len > wav_buf.len) return 0;
            const take = @min(dst.len, self.wav_loaded_len - byte_offset);
            @memcpy(dst[0..take], wav_buf[byte_offset .. byte_offset + take]);
            return take;
        }

        pub fn dapSeekTrack(raw: ?*anyopaque, track_id: u32, position_ms: u32) void {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return));
            if (track_id != self.wav_track_id) return;
            const is_paused = if (self.dap_app_ptr) |dapp| dapp.playback == .paused else false;
            if (self.flac_dec) |*dec| {
                const si = dec.info.stream;
                const target = (@as(u64, position_ms) * @as(u64, si.sample_rate_hz)) / 1000;
                dec.seekToSample(target) catch {};
                self.wav_frame_cursor = dec.samples_out;
                self.wav_streaming = true;
                if (builtin.os.tag == .freestanding) {
                    const ring = DapMod.PcmStagingRing.hardware();
                    ring.beginTrack(track_id, si.sample_rate_hz, si.bits_per_sample, si.channels);
                    if (is_paused) ring.stopStream() else pumpWavFrames(self, 512);
                }
                return;
            }
            if (self.mp3_active) {
                const mdec = mp3DecoderPtr() orelse return;
                mdec.seekMs(position_ms) catch {};
                self.wav_frame_cursor = 0;
                self.wav_streaming = true;
                if (builtin.os.tag == .freestanding) {
                    const ring = DapMod.PcmStagingRing.hardware();
                    ring.beginTrack(track_id, mdec.info.sampleRateHz(), 16, mdec.info.channels());
                    if (is_paused) ring.stopStream() else pumpWavFrames(self, 512);
                }
                return;
            }
            if (self.aiff_info) |ainfo| {
                self.wav_frame_cursor = @intCast(@min(
                    (@as(u64, position_ms) * @as(u64, ainfo.sample_rate_hz)) / 1000,
                    ainfo.frameCount(),
                ));
                self.wav_streaming = true;
                if (builtin.os.tag == .freestanding) {
                    const ring = DapMod.PcmStagingRing.hardware();
                    ring.beginTrack(track_id, ainfo.sample_rate_hz, @intCast(ainfo.sample_size), @intCast(ainfo.channels));
                    if (is_paused) ring.stopStream() else pumpWavFrames(self, 512);
                }
                return;
            }
            const info = self.wav_info orelse return;
            self.wav_frame_cursor = @intCast(@min(
                (@as(u64, position_ms) * @as(u64, info.sample_rate_hz)) / 1000,
                info.frameCount(),
            ));
            self.wav_streaming = true;
            if (builtin.os.tag == .freestanding) {
                const ring = DapMod.PcmStagingRing.hardware();
                ring.beginTrack(track_id, info.sample_rate_hz, @intCast(info.bits_per_sample), @intCast(info.channels));
                if (is_paused) ring.stopStream() else pumpWavFrames(self, 512);
            }
        }

        pub fn dapStateChanged(raw: ?*anyopaque, app: *const DapMod.DapApp) void {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return));
            if (!self.sd_svc.isMounted()) return;
            self.rebindIoPtrs();
            const drec = board.sd_storage.DapStateRecord{
                .volume_half_db = -@as(i16, app.dsp_state.volume.attenuationHalfDb()),
                .route = @backingInt(app.out_ctrl.route),
                .amp_mode = @backingInt(app.out_ctrl.amp_mode),
                .eq_preset = @backingInt(app.dsp_state.preset),
                .dac_filter = @backingInt(app.dsp_state.dac_filter),
                .last_track_id = if (app.currentTrack()) |t| t.id else 0,
                .resume_pos_ms = app.position_ms,
            };
            self.sd_svc.saveDapState(&drec) catch return;
            if (self.favorites.count() > 0) {
                if (self.favorites.encode(&self.favs_io_scratch)) |enc| {
                    _ = self.sd_svc.writeFileAtomic(board.sd_storage.dir_state, board.dap_extras.favs_file_name, enc) catch {};
                } else |_| {}
            }
            self.sd_saves_count +|= 1;
            if (self.settings_app_ptr) |sapp| self.applySettingsStorage(sapp);
        }

        pub fn beginMicRecording(self: *Owner) void {
            const buf = recWavBuf();
            if (buf.len <= board.dap_extras.wav_header_size) return;
            const max_pcm: u32 = @intCast(buf.len - board.dap_extras.wav_header_size);
            var writer = board.dap_extras.WavClipWriter.init(.{ .sample_rate_hz = 48_000, .channels = 2, .bits_per_sample = 16 }, max_pcm) catch return;
            var sink = board.dap_extras.SliceSink{ .buf = buf };
            writer.begin(sink.sink()) catch return;
            self.rec_writer = writer;
            self.rec_written_bytes = sink.written().len;
        }

        pub fn appendMicFramesI32(self: *Owner, frames: []const [2]i32) MicRecordError!usize {
            var writer = &(self.rec_writer orelse return error.NotRecording);
            const buf = recWavBuf();
            if (buf.len <= board.dap_extras.wav_header_size) return error.BufferTooSmall;
            var sink = board.dap_extras.SliceSink{
                .buf = buf,
                .high_water = @min(self.rec_written_bytes, buf.len),
            };
            const added = writer.appendFramesI32(sink.sink(), frames) catch return error.WriteFailed;
            self.rec_written_bytes = sink.written().len;
            return added;
        }

        pub fn finishMicRecording(self: *Owner) MicRecordError!void {
            var writer = self.rec_writer orelse return error.NotRecording;
            self.rec_writer = null;
            const written = self.rec_written_bytes;
            self.rec_written_bytes = 0;

            const wav_bytes = try finalizeMicWavSlice(&writer, recWavBuf(), written);
            if (!self.sd_svc.isMounted()) return error.SdNotMounted;
            var name_buf: [12]u8 = undefined;
            const next_idx: u16 = self.rec_clip_index +| 1;
            const fname = board.dap_extras.formatClipName(next_idx, &name_buf) catch return error.WriteFailed;
            self.rebindIoPtrs();
            _ = self.sd_svc.ensureDir(board.dap_extras.recordings_dir) catch {};
            _ = self.sd_svc.writeFileAtomic(board.dap_extras.recordings_dir, fname, wav_bytes) catch return error.WriteFailed;
            self.rec_clip_index = next_idx;
            self.sd_saves_count +|= 1;
        }

        pub fn cameraCaptureSinkWrite(raw: ?*anyopaque, req: CameraMod.gallery.CaptureRequest) CameraMod.gallery.CaptureError!u32 {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return error.CaptureUnavailable));
            if (!self.sd_svc.isMounted()) return error.SdNotMounted;
            const cam = self.cam_app_ptr orelse return error.CaptureUnavailable;
            if (!cam.has_preview or !self.cam_has_raw_bayer) return error.CaptureUnavailable;

            const jpg_buf = camJpegScratchBuf();
            if (builtin.os.tag != .freestanding or jpg_buf.len == 0) return error.CaptureUnavailable;
            const raw_ptr: [*]const u8 = @ptrFromInt(board.linker_contract.sdram_camera_capture.base);
            const raw8 = raw_ptr[0..board.camera_ceu_driver.preview_bytes];
            const jpg_len = board.cam_color_jpeg.demosaicAndEncodeJpeg(
                raw8,
                board.camera_ceu_driver.preview_width,
                board.camera_ceu_driver.preview_height,
                .{
                    .pattern = .rggb,
                    .enable_awb = true,
                    .enable_gamma = true,
                    .subsampling = .yuv420,
                },
                85,
                jpg_buf,
            ) catch return error.CaptureUnavailable;

            self.rebindIoPtrs();
            const kb = self.sd_svc.saveCameraJpg(req.path, jpg_buf[0..jpg_len]) catch |err| switch (err) {
                error.CardNotPresent, error.NotMounted, error.HotEjectLatched => return error.SdNotMounted,
                error.DiskFull, error.DirectoryFull => return error.StorageFull,
                else => return error.CaptureUnavailable,
            };

            self.cam_captures_saved +|= 1;
            self.sd_photos_count +|= 1;
            self.sd_saves_count +|= 1;

            if (self.launcher_app_ptr) |lapp| {
                var nbuf: [12]u8 = undefined;
                const fname = board.sd_storage.normalizeCameraPhotoName(req.path, &nbuf);
                lapp.recent_feed.record(.photo_capture, "camera", fname, "Saved to SD", req.timestamp_s);
                self.persistRecentState(lapp);
            }
            if (self.settings_app_ptr) |sapp| self.applySettingsStorage(sapp);
            return kb;
        }

        pub fn cameraLoadPhoto(raw: ?*anyopaque, path: []const u8, dst: []u8) anyerror!CameraMod.PhotoPixels {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            if (!self.sd_svc.isMounted()) return error.SdNotMounted;
            self.rebindIoPtrs();
            var nbuf: [12]u8 = undefined;
            const fname = board.sd_storage.normalizeCameraPhotoName(path, &nbuf);
            const n = try self.sd_svc.readFileToBuf(board.sd_storage.dir_camera, fname, dst);
            if (n >= 2 and dst[0] == 0xFF and dst[1] == 0xD8) {
                const jpg_scratch = camJpegScratchBuf();
                if (jpg_scratch.len >= n) {
                    @memcpy(jpg_scratch[0..n], dst[0..n]);
                    const img = try ReaderMod.cbz_decoder.decodeJpegToGray8(jpg_scratch[0..n], dst);
                    return .{ .pixels = img.pixels, .width = img.width, .height = img.height };
                }
                if (n >= dst.len) return error.BufferTooSmall;
                const img = try ReaderMod.cbz_decoder.decodeJpegToGray8(dst[0..n], dst[n..]);
                return .{ .pixels = img.pixels, .width = img.width, .height = img.height };
            }
            const hdr = board.sd_storage.parsePgmHeader(dst[0..n]) orelse return error.CorruptState;
            const px_len: usize = @as(usize, hdr.width) * @as(usize, hdr.height);
            if (hdr.data_offset + px_len > n) return error.CorruptState;
            return .{
                .pixels = dst[hdr.data_offset .. hdr.data_offset + px_len],
                .width = hdr.width,
                .height = hdr.height,
            };
        }

        pub fn cameraDeletePhoto(raw: ?*anyopaque, path: []const u8) anyerror!u32 {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            if (!self.sd_svc.isMounted()) return error.SdNotMounted;
            self.rebindIoPtrs();
            var nbuf: [12]u8 = undefined;
            const fname = board.sd_storage.normalizeCameraPhotoName(path, &nbuf);
            var full_buf: [64]u8 = undefined;
            const full_path = joinDirAndFile(&full_buf, board.sd_storage.dir_camera, fname) orelse
                return error.InvalidPath;
            _ = try self.sd_svc.deleteFile(full_path);
            self.sd_photos_count -|= 1;
            self.sd_saves_count +|= 1;
            if (self.runtime_ptr) |rt| {
                if (self.cam_app_ptr) |capp| {
                    if (self.settings_app_ptr) |sapp| self.pushStorageToApps(rt, sapp, capp);
                    if (self.launcher_app_ptr) |lapp| self.publishMirror(capp, lapp);
                }
            }
            return self.sd_svc.stats.sd_free_kb;
        }

        pub fn reloadBooksLibrary(self: *Owner, reader_app: *ReaderMod.ReaderApp) void {
            const items = self.sd_svc.listBooks(&self.dir_entries_scratch) catch {
                self.sd_books_count = 0;
                _ = reader_app.syncLibraryFromSd(&.{});
                return;
            };
            for (items, 0..) |*it, i| {
                self.books_scratch[i] = .{
                    .name = it.name(),
                    .file_size_bytes = it.file_size,
                    .is_dir = it.is_dir,
                };
            }
            self.sd_books_count = @intCast(reader_app.syncLibraryFromSd(self.books_scratch[0..items.len]));
        }

        pub fn reloadMusicLibrary(self: *Owner, dap_app: *DapMod.DapApp) void {
            const items = self.sd_svc.listMusic(&self.dir_entries_scratch) catch {
                self.sd_music_count = 0;
                self.music_file_count = 0;
                _ = dap_app.syncLibraryFromSd(&.{});
                return;
            };
            const specs = &self.tracks_scratch;
            var count: usize = 0;
            for (items) |*it| {
                if (count >= board.sd_storage.max_dir_list) break;
                const nm = it.name();
                const tid = deterministicTrackId(nm);
                var ref = MusicFileRef{ .track_id = tid };
                const nlen = @min(nm.len, ref.name_buf.len);
                @memcpy(ref.name_buf[0..nlen], nm[0..nlen]);
                ref.name_len = @intCast(nlen);
                self.music_files[count] = ref;

                if (endsWithIgnoreCase(nm, ".CUE")) {
                    if (cueSheetPtr()) |sheet| {
                        const dst = wavScratchBuf();
                        if (dst.len > 0) {
                            if (self.sd_svc.readFileToBuf(board.sd_storage.dir_music, nm, dst)) |cn| {
                                board.aiff_cue_parser.parseCueSheet(dst[0..cn], sheet) catch {};
                            } else |_| {}
                        }
                    }
                    continue;
                }
                const codec: DapMod.library.Codec = if (endsWithIgnoreCase(nm, ".WAV"))
                    .wav
                else if (endsWithIgnoreCase(nm, ".FLAC"))
                    .flac
                else if (endsWithIgnoreCase(nm, ".AIFF") or endsWithIgnoreCase(nm, ".AIF"))
                    .aiff
                else
                    .mp3;
                const dot = std.mem.lastIndexOfScalar(u8, nm, '.') orelse nm.len;
                const title = if (dot > 0) nm[0..dot] else nm;
                specs[count] = .{
                    .id = tid,
                    .title = title,
                    .artist = "--",
                    .album = "MicroSD",
                    .folder = board.sd_storage.dir_music,
                    .codec = codec,
                    .sample_rate_hz = 48_000,
                    .bit_depth = 16,
                    .duration_ms = 0,
                    .track_no = @intCast(count + 1),
                };
                count += 1;
            }
            self.music_file_count = count;
            self.sd_music_count = @intCast(dap_app.syncLibraryFromSd(specs[0..count]));
        }

        pub fn reloadCameraGallery(self: *Owner, camera_app: *CameraMod.CameraApp) void {
            const items = self.sd_svc.listCamera(&self.dir_entries_scratch) catch {
                self.sd_photos_count = 0;
                return;
            };
            camera_app.gal.count = 0;
            var max_id: u32 = 0;
            var loaded: usize = 0;
            for (items) |it| {
                const nm = it.name();
                if (loaded >= CameraMod.gallery.max_photos) break;

                var path_buf: [CameraMod.gallery.max_path_len]u8 = @splat(0);
                const full_path = joinDirAndFile(&path_buf, board.sd_storage.dir_camera, nm) orelse continue;
                const parsed_id = parseImgId(nm) orelse @as(u32, @intCast(loaded + 1));
                if (parsed_id > max_id) max_id = parsed_id;

                var entry = CameraMod.PhotoEntry{
                    .id = parsed_id,
                    .path_len = @intCast(full_path.len),
                    .size_kb = bytesToKbCeil(it.file_size),
                };
                @memcpy(entry.path_buf[0..full_path.len], full_path);

                if (builtin.os.tag == .freestanding and loaded < max_reload_thumbs) {
                    const slot_ptr: [*]u8 = @ptrFromInt(sdram_cam_thumb_base + loaded * cam_thumb_slot_bytes);
                    const slot = slot_ptr[0..cam_thumb_slot_bytes];
                    if (endsWithIgnoreCase(nm, ".JPG")) {
                        const jpg_scratch = camJpegScratchBuf();
                        if (self.sd_svc.readFileToBuf(board.sd_storage.dir_camera, nm, jpg_scratch)) |jn| {
                            if (jn >= 2 and jpg_scratch[0] == 0xFF and jpg_scratch[1] == 0xD8) {
                                if (ReaderMod.cbz_decoder.decodeJpegToGray8(jpg_scratch[0..jn], slot)) |img| {
                                    entry.width = img.width;
                                    entry.height = img.height;
                                    entry.thumb_w = img.width;
                                    entry.thumb_h = img.height;
                                    entry.thumbnail = img.pixels;
                                } else |_| {}
                            }
                        } else |_| {}
                    } else if (endsWithIgnoreCase(nm, ".PGM")) {
                        if (self.sd_svc.readCameraPgm(full_path, slot)) |pgm| {
                            entry.width = pgm.header.width;
                            entry.height = pgm.header.height;
                            entry.thumb_w = pgm.header.width;
                            entry.thumb_h = pgm.header.height;
                            const px_len: usize = @as(usize, pgm.header.width) * @as(usize, pgm.header.height);
                            if (pgm.header.data_offset + px_len <= pgm.total_bytes) {
                                entry.thumbnail = slot[pgm.header.data_offset .. pgm.header.data_offset + px_len];
                            }
                        } else |_| {}
                    }
                }
                camera_app.gal.entries[loaded] = entry;
                loaded += 1;
            }
            camera_app.gal.count = loaded;
            camera_app.gal.next_photo_id = max_id +| 1;
            self.sd_photos_count = @intCast(loaded);
        }
    };
}

test "hw_media_hooks scratch regions, overflow guards, and direct path join are safe" {
    try std.testing.expectEqual(@as(?u32, 1), parseImgId("IMG_0001.PGM"));
    try std.testing.expectEqual(@as(?u32, 42), parseImgId("img_0042.jpg"));
    try std.testing.expectEqual(@as(?u32, null), parseImgId("README.TXT"));
    try std.testing.expectEqual(@as(?u32, null), parseImgId("IMG_99999999999.PGM"));
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), parseImgId("IMG_4294967295.PGM"));
    try std.testing.expectEqual(@as(?u32, null), parseImgId("IMG_4294967296.PGM"));
    try std.testing.expectEqual(@as(u32, 1), bytesToKbCeil(0));
    try std.testing.expectEqual(@as(u32, 1), bytesToKbCeil(1024));
    try std.testing.expectEqual(@as(u32, 2), bytesToKbCeil(1025));
    try std.testing.expectEqual(@as(u32, 4_194_304), bytesToKbCeil(std.math.maxInt(u32)));
    var pbuf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("/DCIM/RA8CAM/IMG_0001.PGM", joinDirAndFile(&pbuf, "/DCIM/RA8CAM", "IMG_0001.PGM").?);
    var tiny: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), joinDirAndFile(&tiny, "/DCIM/RA8CAM", "IMG_0001.PGM"));
    try std.testing.expect(endsWithIgnoreCase("IMG_0001.pgm", ".PGM"));
    try std.testing.expectEqual(deterministicTrackId("TONE_48K.WAV"), deterministicTrackId("tone_48k.wav"));
    try std.testing.expect(deterministicTrackId("tone_48k.wav") != 0);
    const cam_part = board.linker_contract.sdram_camera_capture;
    try std.testing.expect(sdram_cam_thumb_base >= cam_part.base + cam_part.size);
    try std.testing.expect(sdram_cam_thumb_base + sdram_cam_thumb_size <= assets_cache.base + assets_cache.size);
    try std.testing.expect(sdram_epub_scratch_base >= cam_part.base + cam_part.size);
    try std.testing.expectEqual(@as(usize, 0x69C0_0000), sdram_epub_scratch_base);
    try std.testing.expect(sdram_wav_scratch_base >= sdram_epub_scratch_base + sdram_epub_scratch_size);
    try std.testing.expect(sdram_cam_viewer_scratch_base >= sdram_wav_scratch_base + sdram_wav_scratch_size);
    try std.testing.expect(sdram_cam_jpeg_scratch_base >= sdram_rec_wav_base + sdram_rec_wav_size);
    try std.testing.expect(sdram_cam_jpeg_scratch_base + sdram_cam_jpeg_scratch_size <= assets_cache.base + assets_cache.size);

    // RGGB Bayer preview luma conversion preserves uniform gray and weights RGB by BT.601.
    const uniform_bayer: [16]u8 = @splat(180);
    var luma_u: [4]u8 = @splat(0);
    bayerRggb8ToPreviewLuma(&uniform_bayer, 4, 4, &luma_u, 2, 2);
    for (luma_u) |v| try std.testing.expectEqual(@as(u8, 180), v);

    const red_bayer = [_]u8{ 255, 0, 0, 0 };
    var luma_r: [1]u8 = @splat(0);
    bayerRggb8ToPreviewLuma(&red_bayer, 2, 2, &luma_r, 1, 1);
    try std.testing.expectEqual(@as(u8, (77 * 255) >> 8), luma_r[0]);
}

test "finalizeMicWavSlice refuses 0-sample header-only WAV and finalizes real appended PCM" {
    var buf: [256]u8 = @splat(0);
    const max_pcm: u32 = @intCast(buf.len - board.dap_extras.wav_header_size);
    var writer = try board.dap_extras.WavClipWriter.init(
        .{ .sample_rate_hz = 48_000, .channels = 2, .bits_per_sample = 16 },
        max_pcm,
    );
    var sink = board.dap_extras.SliceSink{ .buf = &buf };
    try writer.begin(sink.sink());

    // 0 PCM samples appended must fail honestly rather than writing a 44-byte empty WAV.
    try std.testing.expectError(MicRecordError.NoRxPcmSamples, finalizeMicWavSlice(&writer, &buf, sink.written().len));

    // Appending real stereo frames allows clean WAV finalization with non-zero payload.
    const frames = [_][2]i32{
        .{ 0x1000_0000, -0x1000_0000 },
        .{ 0x2000_0000, -0x2000_0000 },
    };
    const added = try writer.appendFramesI32(sink.sink(), &frames);
    try std.testing.expectEqual(@as(usize, 8), added);
    const wav = try finalizeMicWavSlice(&writer, &buf, sink.written().len);
    try std.testing.expectEqual(@as(usize, board.dap_extras.wav_header_size + 8), wav.len);
    try std.testing.expectEqualStrings("RIFF", wav[0..4]);
    try std.testing.expectEqualStrings("WAVE", wav[8..12]);
    try std.testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, wav[40..44], .little));
}

test "pumpWavFramesInto loops only on repeat.one and stops at EOF for repeat.all and repeat.off" {
    const RepeatMode = enum(u8) { off, all, one };
    const StubRing = struct {
        ctrl: *volatile board.ipc_layout.PcmStagingCtrl,
        words: [*]volatile u32,
        cap_words: u32,

        fn fromSlice(ctrl: *board.ipc_layout.PcmStagingCtrl, buf: []u32) @This() {
            return .{ .ctrl = ctrl, .words = buf.ptr, .cap_words = @intCast(buf.len) };
        }
        fn stopStream(self: *const @This()) void {
            self.ctrl.stream_active = 0;
        }
        fn availableWords(self: *const @This()) u32 {
            const used = self.ctrl.head_words -% self.ctrl.tail_words;
            return if (used > self.cap_words) 0 else used;
        }
        fn freeWords(self: *const @This()) u32 {
            return self.cap_words -| self.availableWords();
        }
        fn writeStereoFrame(self: *const @This(), left: i32, right: i32) bool {
            if (self.freeWords() < 2) return false;
            const mask = self.cap_words - 1;
            const h = self.ctrl.head_words;
            self.words[@intCast(h & mask)] = @bitCast(left);
            self.words[@intCast((h +% 1) & mask)] = @bitCast(right);
            self.ctrl.head_words = h +% 2;
            return true;
        }
    };
    const StubDap = struct {
        pub const PcmStagingRing = StubRing;
        pub const TrackLoadError = error{ LoaderUnavailable, SdNotMounted, TrackNotFound, BufferTooSmall, UnsupportedFormat, IoFailed };
        pub const LoadedTrackInfo = struct {
            track_id: u32 = 0,
            codec: ?enum { wav, flac, mp3, aiff } = null,
            sample_rate_hz: u32 = 0,
            channels: u8 = 0,
            bits_per_sample: u8 = 0,
            duration_ms: u32 = 0,
            total_bytes: usize = 0,
            pcm_data_offset: usize = 0,
            pcm_data_len: usize = 0,
        };
        pub const library = struct {
            pub const Codec = enum { wav, flac, mp3, aiff };
            pub const TrackMeta = struct { id: u32 = 0 };
            pub const TrackSpec = struct {
                id: u32 = 0,
                title: []const u8 = "",
                artist: []const u8 = "",
                album: []const u8 = "",
                folder: []const u8 = "",
                codec: Codec = .wav,
                sample_rate_hz: u32 = 0,
                bit_depth: u8 = 0,
                duration_ms: u32 = 0,
                track_no: u16 = 0,
            };
        };
        pub const DapApp = struct {
            repeat: RepeatMode = .off,
            playback: enum(u8) { stopped, playing, paused } = .playing,
        };
    };
    const StubCam = struct {
        pub const gallery = struct {
            pub const max_photos: usize = 4;
            pub const max_path_len: usize = 64;
            pub const CaptureRequest = struct { path: []const u8 = "", timestamp_s: u32 = 0 };
            pub const CaptureError = error{ CaptureUnavailable, SdNotMounted, StorageFull };
        };
        pub const PhotoEntry = struct {
            id: u32 = 0,
            path_buf: [64]u8 = @splat(0),
            path_len: u8 = 0,
            size_kb: u32 = 0,
            width: u16 = 0,
            height: u16 = 0,
            thumb_w: u16 = 0,
            thumb_h: u16 = 0,
            thumbnail: ?[]const u8 = null,
        };
        pub const PhotoPixels = struct { pixels: []const u8, width: u16, height: u16 };
        pub const CameraApp = struct {};
    };
    const StubReader = struct {
        pub const ReaderApp = struct {};
    };
    const StubOwner = struct {
        wav_streaming: bool = true,
        wav_loaded_len: usize = 0,
        wav_frame_cursor: u64 = 0,
        wav_info: ?board.wav_parser.WavInfo = null,
        aiff_info: ?board.aiff_cue_parser.AiffInfo = null,
        flac_dec: ?board.flac_decoder.Decoder = null,
        mp3_active: bool = false,
        dap_app_ptr: ?*StubDap.DapApp = null,
    };

    // Build a valid 4-frame 16-bit stereo 48 kHz WAV in memory (44 + 16 = 60 bytes).
    var wav_bytes: [60]u8 = @splat(0);
    @memcpy(wav_bytes[0..4], "RIFF");
    std.mem.writeInt(u32, wav_bytes[4..8], 52, .little);
    @memcpy(wav_bytes[8..12], "WAVE");
    @memcpy(wav_bytes[12..16], "fmt ");
    std.mem.writeInt(u32, wav_bytes[16..20], 16, .little);
    std.mem.writeInt(u16, wav_bytes[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, wav_bytes[22..24], 2, .little); // stereo
    std.mem.writeInt(u32, wav_bytes[24..28], 48_000, .little);
    std.mem.writeInt(u32, wav_bytes[28..32], 192_000, .little);
    std.mem.writeInt(u16, wav_bytes[32..34], 4, .little);
    std.mem.writeInt(u16, wav_bytes[34..36], 16, .little);
    @memcpy(wav_bytes[36..40], "data");
    std.mem.writeInt(u32, wav_bytes[40..44], 16, .little);
    for (0..4) |i| {
        const s: i16 = @intCast((i + 1) * 1000);
        std.mem.writeInt(i16, wav_bytes[44 + i * 4 ..][0..2], s, .little);
        std.mem.writeInt(i16, wav_bytes[44 + i * 4 + 2 ..][0..2], -s, .little);
    }
    const info = try board.wav_parser.parseWavHeader(&wav_bytes);
    const Hooks = MediaHooks(StubOwner, StubCam, StubDap, StubReader);

    // 1. repeat == .all must stop at track EOF so DapApp advances to the next track.
    var dapp = StubDap.DapApp{ .repeat = .all };
    var owner = StubOwner{
        .wav_streaming = true,
        .wav_loaded_len = wav_bytes.len,
        .wav_info = info,
        .dap_app_ptr = &dapp,
    };
    var ctrl = board.ipc_layout.PcmStagingCtrl{ .stream_active = 1 };
    var ring_words: [32]u32 = @splat(0);
    const ring = StubRing.fromSlice(&ctrl, &ring_words);

    Hooks.pumpWavFramesInto(&owner, ring, &wav_bytes, 10);
    try std.testing.expectEqual(@as(u32, 8), ctrl.head_words); // exactly 4 stereo frames
    try std.testing.expect(!owner.wav_streaming);
    try std.testing.expectEqual(@as(u8, 0), ctrl.stream_active);

    // 2. repeat == .off also stops cleanly at EOF.
    dapp.repeat = .off;
    owner.wav_streaming = true;
    owner.wav_frame_cursor = 0;
    ctrl = .{ .stream_active = 1 };
    Hooks.pumpWavFramesInto(&owner, ring, &wav_bytes, 10);
    try std.testing.expectEqual(@as(u32, 8), ctrl.head_words);
    try std.testing.expect(!owner.wav_streaming);
    try std.testing.expectEqual(@as(u8, 0), ctrl.stream_active);

    // 3. repeat == .one rewinds seamlessly at EOF and keeps streaming.
    dapp.repeat = .one;
    owner.wav_streaming = true;
    owner.wav_frame_cursor = 0;
    ctrl = .{ .stream_active = 1 };
    Hooks.pumpWavFramesInto(&owner, ring, &wav_bytes, 6);
    try std.testing.expectEqual(@as(u32, 12), ctrl.head_words); // 6 stereo frames (4 + 2 looped)
    try std.testing.expect(owner.wav_streaming);
    try std.testing.expectEqual(@as(u8, 1), ctrl.stream_active);
    try std.testing.expectEqual(@as(u64, 2), owner.wav_frame_cursor);
}

test "pumpWavFramesInto stops cleanly on zero-frame FLAC and MP3 with repeat.one instead of hanging" {
    const StubRing = struct {
        ctrl: *board.ipc_layout.PcmStagingCtrl,
        words: []u32,

        pub fn fromSlice(ctrl: *board.ipc_layout.PcmStagingCtrl, buf: []u32) @This() {
            return .{ .ctrl = ctrl, .words = buf };
        }
        pub fn freeWords(self: @This()) u32 {
            const cap: u32 = @intCast(self.words.len);
            return cap -| (self.ctrl.head_words -% self.ctrl.tail_words);
        }
        pub fn writeStereoFrame(self: @This(), left: i32, right: i32) bool {
            if (self.freeWords() < 2) return false;
            const mask: u32 = @intCast(self.words.len - 1);
            const h = self.ctrl.head_words;
            self.words[h & mask] = @bitCast(left);
            self.words[(h +% 1) & mask] = @bitCast(right);
            self.ctrl.head_words = h +% 2;
            return true;
        }
        pub fn stopStream(self: @This()) void {
            self.ctrl.stream_active = 0;
        }
    };
    const StubDap = struct {
        pub const PcmStagingRing = StubRing;
        pub const RepeatMode = enum(u8) { off, all, one };
        pub const TrackLoadResult = struct {
            total_frames: u64 = 0,
            sample_rate_hz: u32 = 44_100,
            bit_depth: u8 = 16,
            channels: u8 = 2,
            pcm_data_offset: usize = 0,
            pcm_data_len: usize = 0,
        };
        pub const library = struct {
            pub const Codec = enum { wav, flac, mp3, aiff };
            pub const TrackMeta = struct { id: u32 = 0 };
            pub const TrackSpec = struct {
                id: u32 = 0,
                title: []const u8 = "",
                artist: []const u8 = "",
                album: []const u8 = "",
                folder: []const u8 = "",
                codec: Codec = .wav,
                sample_rate_hz: u32 = 0,
                bit_depth: u8 = 0,
                duration_ms: u32 = 0,
                track_no: u16 = 0,
            };
        };
        pub const DapApp = struct {
            repeat: RepeatMode = .one,
            playback: enum(u8) { stopped, playing, paused } = .playing,
        };
    };
    const StubCam = struct {
        pub const gallery = struct {
            pub const max_photos: usize = 4;
            pub const max_path_len: usize = 64;
            pub const CaptureRequest = struct { path: []const u8 = "", timestamp_s: u32 = 0 };
            pub const CaptureError = error{ CaptureUnavailable, SdNotMounted, StorageFull };
        };
        pub const PhotoEntry = struct {
            id: u32 = 0,
            path_buf: [64]u8 = @splat(0),
            path_len: u8 = 0,
            size_kb: u32 = 0,
            width: u16 = 0,
            height: u16 = 0,
            thumb_w: u16 = 0,
            thumb_h: u16 = 0,
            thumbnail: ?[]const u8 = null,
        };
        pub const PhotoPixels = struct { pixels: []const u8, width: u16, height: u16 };
        pub const CameraApp = struct {};
    };
    const StubReader = struct {
        pub const ReaderApp = struct {};
    };
    const StubOwner = struct {
        wav_streaming: bool = true,
        wav_loaded_len: usize = 0,
        wav_frame_cursor: u64 = 0,
        wav_info: ?board.wav_parser.WavInfo = null,
        aiff_info: ?board.aiff_cue_parser.AiffInfo = null,
        flac_dec: ?board.flac_decoder.Decoder = null,
        mp3_active: bool = false,
        dap_app_ptr: ?*StubDap.DapApp = null,
    };

    const Hooks = MediaHooks(StubOwner, StubCam, StubDap, StubReader);

    // 1. Metadata-only (0-frame) FLAC with repeat == .one must break cleanly after 1 rewind.
    var flac_bytes: [42]u8 = @splat(0);
    @memcpy(flac_bytes[0..4], "fLaC");
    flac_bytes[4] = 0x80; // last metadata block, type 0 = STREAMINFO
    flac_bytes[7] = 34; // STREAMINFO length = 34 bytes
    std.mem.writeInt(u16, flac_bytes[8..10], 16, .big); // min_block_size
    std.mem.writeInt(u16, flac_bytes[10..12], 16, .big); // max_block_size
    // sample_rate=44100 (20 bits), channels-1=1 (3 bits), bps-1=15 (5 bits), total_samples=0 (36 bits)
    const sr: u32 = 44_100;
    flac_bytes[18] = @truncate(sr >> 12);
    flac_bytes[19] = @truncate(sr >> 4);
    flac_bytes[20] = @as(u8, @truncate((sr & 0x0F) << 4)) | (@as(u8, 1) << 1) | 0; // bps-1 = 15 = 0b01111 -> top bit 0
    flac_bytes[21] = 0xF0; // low 4 bits of bps-1 (15) in upper nibble, top 4 bits of total_samples = 0

    var planar: [32]i32 = @splat(0);
    const flac_dec = try board.flac_decoder.Decoder.init(&flac_bytes, &planar, .{});

    var dapp = StubDap.DapApp{ .repeat = .one };
    var flac_owner = StubOwner{
        .wav_streaming = true,
        .flac_dec = flac_dec,
        .dap_app_ptr = &dapp,
    };
    var ctrl = board.ipc_layout.PcmStagingCtrl{ .stream_active = 1 };
    var ring_words: [32]u32 = @splat(0);
    const ring = StubRing.fromSlice(&ctrl, &ring_words);

    Hooks.pumpWavFramesInto(&flac_owner, ring, &.{}, 16);
    try std.testing.expectEqual(@as(u32, 0), ctrl.head_words);
    try std.testing.expect(!flac_owner.wav_streaming);
    try std.testing.expectEqual(@as(u8, 0), ctrl.stream_active);

    // 2. Truncated / 0-frame MP3 with repeat == .one must break cleanly and clear mp3_active.
    const mdec = try std.testing.allocator.create(board.mp3_decoder.Decoder);
    defer std.testing.allocator.destroy(mdec);
    mdec.* = .{};
    mdec.initInPlace(.{
        .first_frame = .{
            .version = .mpeg1,
            .has_crc = false,
            .bitrate_kbps = 128,
            .sample_rate_hz = 44_100,
            .sr_code = 0,
            .padding = false,
            .private_bit = false,
            .channel_mode = .stereo,
            .mode_ext = 0,
            .copyright = false,
            .original = false,
            .emphasis = 0,
            .frame_bytes = 417,
            .samples_per_frame = 1152,
            .side_info_bytes = 32,
        },
        .audio_offset = 0,
        .audio_end = 0,
    }, &.{}, .{});
    test_mp3_dec_ptr = mdec;
    defer test_mp3_dec_ptr = null;

    var mp3_owner = StubOwner{
        .wav_streaming = true,
        .mp3_active = true,
        .dap_app_ptr = &dapp,
    };
    ctrl = .{ .stream_active = 1 };
    Hooks.pumpWavFramesInto(&mp3_owner, ring, &.{}, 16);
    try std.testing.expectEqual(@as(u32, 0), ctrl.head_words);
    try std.testing.expect(!mp3_owner.wav_streaming);
    try std.testing.expect(!mp3_owner.mp3_active);
    try std.testing.expectEqual(@as(u8, 0), ctrl.stream_active);
}
