//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Reader, DAP (WAV -> PcmStagingRing), and Camera Gallery SD hooks
//! for `src/hw_services.zig`.

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");

const board_controls = @import("hw_board_controls.zig");
const reader_persist_mod = @import("hw_reader_persist.zig");
const book_indexer_mod = @import("hw_book_indexer.zig");
const media_scan_mod = @import("hw_media_scan.zig");
const media_codecs_mod = @import("hw_media_codecs.zig");
pub const sdram_epub_scratch_base = board_controls.sdram_epub_scratch_base;
pub const sdram_epub_scratch_size = board_controls.sdram_epub_scratch_size;
pub const sdram_wav_scratch_base = board_controls.sdram_wav_scratch_base;
pub const sdram_wav_scratch_size = board_controls.sdram_wav_scratch_size;
pub const sdram_cam_viewer_scratch_base = board_controls.sdram_cam_viewer_scratch_base;
pub const sdram_cam_viewer_scratch_size = board_controls.sdram_cam_viewer_scratch_size;
pub const sdram_flac_planar_base = board_controls.sdram_flac_planar_base;
pub const sdram_flac_planar_size = board_controls.sdram_flac_planar_size;
pub const cam_thumb_slot_bytes = board_controls.cam_thumb_slot_bytes;
pub const max_reload_thumbs = board_controls.max_reload_thumbs;
pub const sdram_cam_thumb_base = board_controls.sdram_cam_thumb_base;
pub const sdram_cam_thumb_size = board_controls.sdram_cam_thumb_size;
pub const sdram_mp3_dec_base = board_controls.sdram_mp3_dec_base;
pub const sdram_mp3_dec_size = board_controls.sdram_mp3_dec_size;
pub const sdram_cue_sheet_base = board_controls.sdram_cue_sheet_base;
pub const sdram_cue_sheet_size = board_controls.sdram_cue_sheet_size;
pub const sdram_rec_wav_base = board_controls.sdram_rec_wav_base;
pub const sdram_rec_wav_size = board_controls.sdram_rec_wav_size;
pub const sdram_cam_jpeg_scratch_base = board_controls.sdram_cam_jpeg_scratch_base;
pub const sdram_cam_jpeg_scratch_size = board_controls.sdram_cam_jpeg_scratch_size;
pub const sdram_media_scratch_end = board_controls.sdram_media_scratch_end;
pub const MicRecordError = board_controls.MicRecordError;
pub const finalizeMicWavSlice = board_controls.finalizeMicWavSlice;
pub const bayerRggb8ToPreviewLuma = board_controls.bayerRggb8ToPreviewLuma;
pub const deterministicTrackId = board_controls.deterministicTrackId;
pub const endsWithIgnoreCase = board_controls.endsWithIgnoreCase;
pub const parseImgId = board_controls.parseImgId;
pub const bytesToKbCeil = board_controls.bytesToKbCeil;
pub const joinDirAndFile = board_controls.joinDirAndFile;
pub const AudioStreamWin = board_controls.AudioStreamWin;
pub const PersistCoalescer = board_controls.PersistCoalescer;
pub const mic_flush_chunk_bytes = board_controls.mic_flush_chunk_bytes;
pub const mic_stream_max_pcm_bytes = board_controls.mic_stream_max_pcm_bytes;
pub const MusicFileRef = board_controls.MusicFileRef;
pub const epubScratchBuf = board_controls.epubScratchBuf;
pub const wavScratchBuf = board_controls.wavScratchBuf;
pub const camViewerScratchBuf = board_controls.camViewerScratchBuf;
pub const flacPlanarBuf = board_controls.flacPlanarBuf;
pub const cueSheetPtr = board_controls.cueSheetPtr;
pub const recWavBuf = board_controls.recWavBuf;
pub const camJpegScratchBuf = board_controls.camJpegScratchBuf;

var test_mp3_dec_ptr: ?*board.mp3_decoder.Decoder = null;
pub fn mp3DecoderPtr() ?*board.mp3_decoder.Decoder {
    return if (builtin.os.tag == .freestanding) @ptrFromInt(sdram_mp3_dec_base) else if (builtin.is_test) test_mp3_dec_ptr else null;
}

pub fn MediaHooks(
    comptime Owner: type,
    comptime CameraMod: type,
    comptime DapMod: type,
    comptime ReaderMod: type,
) type {
    return struct {
        const ReaderPersist = reader_persist_mod.ReaderPersistOps(Owner, ReaderMod);
        const BookIndexer = book_indexer_mod.BookIndexerOps(Owner, ReaderMod);
        const MediaScan = media_scan_mod.MediaScanOps(Owner, DapMod, ReaderMod);

        pub noinline fn readerLoadBook(raw: ?*anyopaque, path: []const u8, dst: []u8) anyerror!usize {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            if (!self.sd_svc.isMounted()) return error.NotMounted;
            self.rebindIoPtrs();
            if (std.mem.startsWith(u8, path, board.sd_storage.dir_books ++ "/")) {
                const fname = path[board.sd_storage.dir_books.len + 1 ..];
                if (std.mem.indexOfScalar(u8, fname, '/') == null) return self.sd_svc.readFileToBuf(board.sd_storage.dir_books, fname, dst);
            }
            return self.sd_svc.readFile(path, dst);
        }

        var audio_stream: AudioStreamWin = .{};
        var state_coalescer: PersistCoalescer = .{};
        var mic_sd_active: bool = false;
        var mic_stage_len: usize = 0;
        var mic_sd_off: u32 = 0;
        var mic_tmp_name: [12]u8 = @splat(0);
        var mic_tmp_len: u8 = 0;
        var mic_tmp_writer: if (@hasField(Owner, "sd_svc") and @hasDecl(@FieldType(Owner, "sd_svc"), "openTempRandomWriter"))
            @typeInfo(@typeInfo(@TypeOf(@field(@FieldType(Owner, "sd_svc"), "openTempRandomWriter"))).@"fn".return_type.?).error_union.payload
        else
            u8 = undefined;

        fn ownerNowMs(self: *const Owner) u64 {
            return if (@hasField(Owner, "last_uptime_ms")) self.last_uptime_ms else 0;
        }
        pub fn flushPendingDeviceState(self: *Owner, force: bool) bool {
            if ((!state_coalescer.dirty and !force) or !@hasDecl(Owner, "persistDeviceState") or !state_coalescer.shouldFlush(ownerNowMs(self), force)) return false;
            if (!self.persistDeviceState()) {
                state_coalescer.dirty = true;
                return false;
            }
            if (@hasField(Owner, "settings_app_ptr")) if (self.settings_app_ptr) |sapp| self.applySettingsStorage(sapp);
            return true;
        }
        pub fn resetCoalescerForTest() void {
            state_coalescer.reset();
        }

        pub noinline fn readerStateChanged(raw: ?*anyopaque, app: *const ReaderMod.ReaderApp) void {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return));
            ReaderPersist.handleReaderStateChanged(self, app, &state_coalescer, ownerNowMs(self));
        }

        fn refillAudioWindow(self: *Owner, dst: []u8, file_off: u64, keep_bytes: usize) bool {
            if (!audio_stream.active or dst.len <= keep_bytes) return false;
            if (!comptime (@hasField(Owner, "sd_svc") and @hasDecl(@FieldType(Owner, "sd_svc"), "readFileRange"))) return false;
            if (!self.sd_svc.isMounted()) return false;
            if (@hasDecl(Owner, "rebindIoPtrs")) self.rebindIoPtrs();
            const read_off = file_off + keep_bytes;
            if (read_off >= audio_stream.file_size) return false;
            const got = self.sd_svc.readFileRange(audio_stream.path(), read_off, dst[keep_bytes..]) catch return false;
            if (got == 0) return false;
            audio_stream.win_file_off = file_off;
            audio_stream.win_len = keep_bytes + got;
            if (@hasField(Owner, "wav_loaded_len")) self.wav_loaded_len = audio_stream.win_len;
            return true;
        }

        fn ensureStreamSpan(self: *Owner, foff: u64, span: usize) ?usize {
            if (foff < audio_stream.win_file_off or foff + span > audio_stream.win_file_off + audio_stream.win_len)
                _ = refillAudioWindow(self, wavScratchBuf(), foff, 0);
            if (foff >= audio_stream.win_file_off and foff + span <= audio_stream.win_file_off + audio_stream.win_len)
                return @intCast(foff - audio_stream.win_file_off);
            return null;
        }

        fn readStreamAiffFrame(self: *Owner, ainfo: board.aiff_cue_parser.AiffInfo, file_bytes: []const u8, cursor: u64) ?board.aiff_cue_parser.PcmFrameI32 {
            if (!audio_stream.active) return board.aiff_cue_parser.readPcmFrameI32(ainfo, file_bytes, @intCast(cursor));
            const fb = ainfo.frameBytes();
            const rel = ensureStreamSpan(self, @as(u64, ainfo.data_offset) + cursor * fb, fb) orelse return null;
            var w = ainfo;
            w.data_offset = rel;
            w.data_len = audio_stream.win_len - rel;
            return board.aiff_cue_parser.readPcmFrameI32(w, wavScratchBuf()[0..audio_stream.win_len], 0);
        }

        fn readStreamWavFrame(self: *Owner, info: board.wav_parser.WavInfo, file_bytes: []const u8, cursor: u64) ?board.wav_parser.PcmFrameI32 {
            if (!audio_stream.active) return board.wav_parser.readPcmFrameI32(info, file_bytes, @intCast(cursor));
            const fb = info.frameBytes();
            const rel = ensureStreamSpan(self, @as(u64, info.data_offset) + cursor * fb, fb) orelse return null;
            var w = info;
            w.data_offset = rel;
            w.data_len = audio_stream.win_len - rel;
            return board.wav_parser.readPcmFrameI32(w, wavScratchBuf()[0..audio_stream.win_len], 0);
        }

        pub fn pumpWavFrames(self: *Owner, max_frames: usize) void {
            if (builtin.os.tag != .freestanding) return;
            _ = flushPendingDeviceState(self, false);
            if (@hasField(Owner, "mic_capture_active") and self.mic_capture_active) {
                _ = drainCpu1MicRxFrames(self, 128);
            }
            if (!self.wav_streaming) return;
            pumpWavFramesInto(self, DapMod.PcmStagingRing.hardware(), wavScratchBuf(), max_frames);
        }

        pub fn pumpWavFramesInto(
            self: *Owner,
            ring: DapMod.PcmStagingRing,
            wav_buf: []const u8,
            max_frames: usize,
        ) void {
            if (!self.wav_streaming) return;
            const loop_one = if (self.dap_app_ptr) |dapp| dapp.repeat == .one else false;
            if (media_codecs_mod.isExtActive()) {
                var ext_buf: [32]board.wav_parser.PcmFrameI32 = undefined;
                var esent: usize = 0;
                while (esent < max_frames and ring.freeWords() >= 2) {
                    const want = @min(ext_buf.len, @min(max_frames - esent, ring.freeWords() / 2));
                    if (want == 0) break;
                    const got = media_codecs_mod.readExtBatch(ext_buf[0..want], loop_one, &self.wav_frame_cursor);
                    if (got == 0) {
                        if (!loop_one) {
                            self.wav_streaming = false;
                            ring.stopStream();
                        }
                        break;
                    }
                    for (ext_buf[0..got]) |fr| {
                        if (!ring.writeStereoFrame(fr.left, fr.right)) break;
                    }
                    esent += got;
                }
                return;
            }
            if (media_codecs_mod.statePtr().hitCueEnd(self.wav_frame_cursor)) {
                self.wav_streaming = false;
                ring.stopStream();
                return;
            }
            if (self.flac_dec) |*dec| {
                var sent: usize = 0;
                var rewound_since_frame = false;
                var frames_buf: [32]board.flac_decoder.PcmFrameI32 = undefined;
                while (sent < max_frames and ring.freeWords() >= 2) {
                    const free_frames: usize = ring.freeWords() / 2;
                    const want = @min(frames_buf.len, @min(max_frames - sent, free_frames));
                    if (want == 0) break;
                    if (audio_stream.active and (dec.file.len -| dec.pos) < AudioStreamWin.flac_refill_low_water and
                        audio_stream.win_file_off + dec.file.len < audio_stream.file_size)
                    {
                        const dst_w = wavScratchBuf();
                        if (dst_w.len >= dec.file.len and dec.pos > 0) {
                            const rem = dec.file.len - dec.pos;
                            std.mem.copyForwards(u8, dst_w[0..rem], dst_w[dec.pos..dec.file.len]);
                            if (refillAudioWindow(self, dst_w, audio_stream.win_file_off + dec.pos, rem)) {
                                dec.file = dst_w[0..audio_stream.win_len];
                                dec.pos = 0;
                            }
                        }
                    }
                    const got = dec.readPcmFramesI32(frames_buf[0..want]) catch {
                        self.wav_streaming = false;
                        ring.stopStream();
                        break;
                    };
                    if (got == 0) {
                        const loop_ok = if (self.dap_app_ptr) |dapp| dapp.repeat == .one else false;
                        if (loop_ok and !rewound_since_frame) {
                            if (audio_stream.active and audio_stream.win_file_off > 0) {
                                const dst_w = wavScratchBuf();
                                if (refillAudioWindow(self, dst_w, 0, 0)) dec.file = dst_w[0..audio_stream.win_len];
                            }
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
                    if (audio_stream.active and (mdec.file.len -| mdec.pos) < AudioStreamWin.mp3_refill_low_water and
                        audio_stream.win_file_off + mdec.file.len < audio_stream.file_size)
                    {
                        const dst_w = wavScratchBuf();
                        if (dst_w.len >= mdec.file.len and mdec.pos > 0) {
                            const rem = mdec.file.len - mdec.pos;
                            std.mem.copyForwards(u8, dst_w[0..rem], dst_w[mdec.pos..mdec.file.len]);
                            if (refillAudioWindow(self, dst_w, audio_stream.win_file_off + mdec.pos, rem)) {
                                mdec.file = dst_w[0..audio_stream.win_len];
                                mdec.info.audio_end = audio_stream.win_len;
                                mdec.pos = 0;
                            }
                        }
                    }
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
                    const fr = readStreamAiffFrame(self, ainfo, file_bytes, self.wav_frame_cursor) orelse {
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
                const fr = readStreamWavFrame(self, info, file_bytes, self.wav_frame_cursor) orelse {
                    self.wav_streaming = false;
                    ring.stopStream();
                    break;
                };
                if (!ring.writeStereoFrame(fr.left, fr.right)) break;
                self.wav_frame_cursor += 1;
            }
        }

        fn startRingFmt(self: *Owner, track_id: u32, sr: u32, bps: u8, ch: u8, fmt: u8, dsd_code: u8, paused: bool) void {
            if (builtin.os.tag != .freestanding) return;
            const ring = DapMod.PcmStagingRing.hardware();
            const spd: u8 = if (self.dap_app_ptr) |dapp| dapp.playback_speed_pct else 100;
            ring.beginTrackWithFormat(track_id, sr, bps, ch, fmt, dsd_code, spd);
            if (paused) ring.stopStream() else pumpWavFrames(self, 512);
        }

        fn startRing(self: *Owner, track_id: u32, sr: u32, bps: u8, ch: u8, paused: bool) void {
            startRingFmt(self, track_id, sr, bps, ch, 0, 0, paused);
        }

        fn seekRing(self: *Owner, track_id: u32, sr: u32, bps: u8, ch: u8, paused: bool) void {
            if (builtin.os.tag != .freestanding) return;
            const ring = DapMod.PcmStagingRing.hardware();
            ring.seekTrack(track_id, sr, bps, ch);
            if (paused) ring.stopStream() else pumpWavFrames(self, 512);
        }

        fn resetDecoders(self: *Owner, track_id: u32, loaded_len: usize) void {
            self.wav_track_id = track_id;
            self.wav_loaded_len = loaded_len;
            self.wav_info = null;
            self.flac_dec = null;
            self.aiff_info = null;
            self.mp3_active = false;
            media_codecs_mod.statePtr().reset();
            self.wav_frame_cursor = 0;
            self.wav_streaming = true;
        }

        pub noinline fn dapLoadTrack(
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
            audio_stream.reset();
            var full_pbuf: [96]u8 = undefined;
            const full_path = if (fname.len > 0 and fname[0] == '/')
                fname
            else
                (joinDirAndFile(&full_pbuf, board.sd_storage.dir_music, fname) orelse return error.TrackNotFound);
            const f_dir = media_scan_mod.dirName(full_path);
            const f_base = media_scan_mod.baseName(full_path);
            const n = blk: {
                if (comptime (@hasDecl(@FieldType(Owner, "sd_svc"), "statFileSize") and @hasDecl(@FieldType(Owner, "sd_svc"), "readFileRange"))) {
                    const fsize = self.sd_svc.statFileSize(full_path) catch |err| switch (err) {
                        error.CardNotPresent, error.NotMounted, error.HotEjectLatched => return error.SdNotMounted,
                        error.NotFound => return error.TrackNotFound,
                        else => return error.IoFailed,
                    };
                    if (fsize > dst.len) {
                        const got = self.sd_svc.readFileRange(full_path, 0, dst) catch return error.IoFailed;
                        audio_stream.active = true;
                        audio_stream.track_id = track.id;
                        audio_stream.file_size = fsize;
                        audio_stream.win_file_off = 0;
                        audio_stream.win_len = got;
                        audio_stream.setPath(full_path);
                        break :blk got;
                    }
                }
                break :blk self.sd_svc.readFileToBuf(f_dir, f_base, dst) catch |err| switch (err) {
                    error.CardNotPresent, error.NotMounted, error.HotEjectLatched => return error.SdNotMounted,
                    error.NotFound => return error.TrackNotFound,
                    error.BufferTooSmall => return error.BufferTooSmall,
                    else => return error.IoFailed,
                };
            };

            const cov_opt = MediaScan.decodeCoverArtForTrack(self, full_path, dst[0..n]);
            var loaded = try loadDecodedTrack(self, track, fname, dst[0..n], start_ms);
            if (cov_opt) |cv| {
                loaded.cover_art_pixels = cv.pixels;
                loaded.cover_art_w = cv.width;
                loaded.cover_art_h = cv.height;
                loaded.cover_art_stride = cv.stride;
            }
            return loaded;
        }

        noinline fn loadDecodedTrack(self: *Owner, track: *const DapMod.library.TrackMeta, fname: []const u8, data: []const u8, start_ms: u32) DapMod.TrackLoadError!DapMod.LoadedTrackInfo {
            if (media_codecs_mod.tryLoadExtCodec(DapMod, track.id, data, start_ms, track.cue_end_ms)) |ext_info| {
                const est = media_codecs_mod.statePtr().*;
                resetDecoders(self, track.id, data.len);
                media_codecs_mod.statePtr().* = est;
                self.wav_frame_cursor = (@as(u64, start_ms) * @as(u64, est.sample_rate_hz)) / 1000;
                startRingFmt(self, track.id, est.sample_rate_hz, est.bit_depth, est.channels, est.audio_format, est.dsd_rate_code, false);
                return ext_info;
            }
            if (board.flac_decoder.isFlac(data)) return loadFlacTrack(self, track, data, start_ms);
            if (loadAiffTrack(self, track, data, start_ms)) |ai| return ai;
            if (endsWithIgnoreCase(fname, ".MP3")) return loadMp3Track(self, track, data, start_ms);
            return loadWavTrack(self, track, data, start_ms);
        }
        noinline fn loadFlacTrack(self: *Owner, track: *const DapMod.library.TrackMeta, data: []const u8, start_ms: u32) DapMod.TrackLoadError!DapMod.LoadedTrackInfo {
            var dec = board.flac_decoder.Decoder.init(data, flacPlanarBuf(), .{ .verify_md5 = false, .conceal_errors = true }) catch |err| switch (err) {
                error.BufferTooSmall => return error.BufferTooSmall,
                else => return error.UnsupportedFormat,
            };
            const si = dec.info.stream;
            if (start_ms > 0) dec.seekToSample((@as(u64, start_ms) * @as(u64, si.sample_rate_hz)) / 1000) catch {};
            resetDecoders(self, track.id, data.len);
            self.flac_dec = dec;
            media_codecs_mod.statePtr().setCueBounds(si.sample_rate_hz, track.cue_offset_ms, track.cue_end_ms);
            self.wav_frame_cursor = dec.samples_out;
            startRing(self, track.id, si.sample_rate_hz, si.bits_per_sample, si.channels, false);
            const flac_bytes = if (audio_stream.active) @as(usize, @intCast(@min(audio_stream.file_size, std.math.maxInt(usize)))) else data.len;
            return .{
                .track_id = track.id,
                .codec = .flac,
                .sample_rate_hz = si.sample_rate_hz,
                .channels = si.channels,
                .bits_per_sample = si.bits_per_sample,
                .duration_ms = dec.info.durationMs(),
                .bitrate_kbps = dec.info.averageBitrateKbps(flac_bytes),
                .total_bytes = flac_bytes,
                .pcm_data_offset = dec.info.audio_offset,
                .pcm_data_len = flac_bytes -| dec.info.audio_offset,
            };
        }
        noinline fn loadAiffTrack(self: *Owner, track: *const DapMod.library.TrackMeta, data: []const u8, start_ms: u32) ?DapMod.LoadedTrackInfo {
            const ainfo = board.aiff_cue_parser.parseAiffHeader(data) catch return null;
            resetDecoders(self, track.id, data.len);
            self.aiff_info = ainfo;
            media_codecs_mod.statePtr().setCueBounds(ainfo.sample_rate_hz, track.cue_offset_ms, track.cue_end_ms);
            self.wav_frame_cursor = @intCast(@min((@as(u64, start_ms) * @as(u64, ainfo.sample_rate_hz)) / 1000, ainfo.frameCount()));
            startRing(self, track.id, ainfo.sample_rate_hz, @intCast(ainfo.sample_size), @intCast(ainfo.channels), false);
            return .{
                .track_id = track.id,
                .codec = .aiff,
                .sample_rate_hz = ainfo.sample_rate_hz,
                .channels = @intCast(ainfo.channels),
                .bits_per_sample = @intCast(ainfo.sample_size),
                .duration_ms = ainfo.durationMs(),
                .total_bytes = data.len,
                .pcm_data_offset = ainfo.data_offset,
                .pcm_data_len = ainfo.data_len,
            };
        }
        noinline fn loadMp3Track(self: *Owner, track: *const DapMod.library.TrackMeta, data: []const u8, start_ms: u32) DapMod.TrackLoadError!DapMod.LoadedTrackInfo {
            const minfo = board.mp3_decoder.parseMp3Header(data) catch return error.UnsupportedFormat;
            var mp3_ok = false;
            if (mp3DecoderPtr()) |mdec| {
                mdec.initInPlace(minfo, data, .{ .conceal_errors = true });
                if (start_ms > 0) mdec.seekMs(start_ms) catch {};
                mp3_ok = true;
            }
            resetDecoders(self, track.id, data.len);
            self.mp3_active = mp3_ok;
            self.wav_streaming = mp3_ok;
            if (mp3_ok) startRing(self, track.id, minfo.sampleRateHz(), 16, minfo.channels(), false);
            media_codecs_mod.statePtr().setCueBounds(minfo.sampleRateHz(), track.cue_offset_ms, track.cue_end_ms);
            self.wav_frame_cursor = (@as(u64, start_ms) * @as(u64, minfo.sampleRateHz())) / 1000;
            return .{
                .track_id = track.id,
                .codec = .mp3,
                .sample_rate_hz = minfo.sampleRateHz(),
                .channels = minfo.channels(),
                .bits_per_sample = 16,
                .duration_ms = minfo.durationMs(),
                .bitrate_kbps = minfo.averageBitrateKbps(),
                .total_bytes = data.len,
                .pcm_data_offset = minfo.audio_offset,
                .pcm_data_len = minfo.audioBytes(),
            };
        }
        noinline fn loadWavTrack(self: *Owner, track: *const DapMod.library.TrackMeta, data: []const u8, start_ms: u32) DapMod.TrackLoadError!DapMod.LoadedTrackInfo {
            const info = board.wav_parser.parseWavHeader(data) catch return error.UnsupportedFormat;
            resetDecoders(self, track.id, data.len);
            self.wav_info = info;
            media_codecs_mod.statePtr().setCueBounds(info.sample_rate_hz, track.cue_offset_ms, track.cue_end_ms);
            self.wav_frame_cursor = @intCast(@min((@as(u64, start_ms) * @as(u64, info.sample_rate_hz)) / 1000, info.frameCount()));
            startRing(self, track.id, info.sample_rate_hz, @intCast(info.bits_per_sample), @intCast(info.channels), false);
            return .{
                .track_id = track.id,
                .codec = .wav,
                .sample_rate_hz = info.sample_rate_hz,
                .channels = @intCast(info.channels),
                .bits_per_sample = @intCast(info.bits_per_sample),
                .duration_ms = info.durationMs(),
                .total_bytes = data.len,
                .pcm_data_offset = info.data_offset,
                .pcm_data_len = info.data_len,
            };
        }

        pub fn dapStreamTrackChunk(raw: ?*anyopaque, track_id: u32, byte_offset: usize, dst: []u8) DapMod.TrackLoadError!usize {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return error.LoaderUnavailable));
            if (track_id != self.wav_track_id or self.wav_loaded_len == 0) return error.TrackNotFound;
            if (audio_stream.active and audio_stream.track_id == track_id) {
                if (comptime @hasDecl(@FieldType(Owner, "sd_svc"), "readFileRange")) {
                    self.rebindIoPtrs();
                    return self.sd_svc.readFileRange(audio_stream.path(), byte_offset, dst) catch return error.IoFailed;
                }
            }
            const wav_buf = wavScratchBuf();
            if (byte_offset >= self.wav_loaded_len or self.wav_loaded_len > wav_buf.len) return 0;
            const take = @min(dst.len, self.wav_loaded_len - byte_offset);
            @memcpy(dst[0..take], wav_buf[byte_offset .. byte_offset + take]);
            return take;
        }

        pub noinline fn dapSeekTrack(raw: ?*anyopaque, track_id: u32, position_ms: u32) void {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return));
            if (track_id != self.wav_track_id) return;
            const is_paused = if (self.dap_app_ptr) |dapp| dapp.playback == .paused else false;
            if (media_codecs_mod.seekExtCodec(track_id, position_ms, &self.wav_frame_cursor)) {
                const est = media_codecs_mod.statePtr();
                self.wav_streaming = true;
                seekRing(self, track_id, est.sample_rate_hz, est.bit_depth, est.channels, is_paused);
                return;
            }
            if (self.flac_dec) |*dec| {
                const si = dec.info.stream;
                if (audio_stream.active and audio_stream.win_file_off > 0) {
                    const dst_w = wavScratchBuf();
                    if (refillAudioWindow(self, dst_w, 0, 0)) dec.file = dst_w[0..audio_stream.win_len];
                }
                dec.seekToSample((@as(u64, position_ms) * @as(u64, si.sample_rate_hz)) / 1000) catch {};
                self.wav_frame_cursor = dec.samples_out;
                self.wav_streaming = true;
                seekRing(self, track_id, si.sample_rate_hz, si.bits_per_sample, si.channels, is_paused);
                return;
            }
            if (self.mp3_active) {
                const mdec = mp3DecoderPtr() orelse return;
                if (audio_stream.active and audio_stream.win_file_off > 0) {
                    const dst_w = wavScratchBuf();
                    if (refillAudioWindow(self, dst_w, 0, 0)) {
                        mdec.file = dst_w[0..audio_stream.win_len];
                        mdec.info.audio_end = audio_stream.win_len;
                    }
                }
                mdec.seekMs(position_ms) catch {};
                self.wav_frame_cursor = (@as(u64, position_ms) * @as(u64, mdec.info.sampleRateHz())) / 1000;
                self.wav_streaming = true;
                seekRing(self, track_id, mdec.info.sampleRateHz(), 16, mdec.info.channels(), is_paused);
                return;
            }
            if (self.aiff_info) |ainfo| {
                self.wav_frame_cursor = @intCast(@min((@as(u64, position_ms) * @as(u64, ainfo.sample_rate_hz)) / 1000, ainfo.frameCount()));
                self.wav_streaming = true;
                seekRing(self, track_id, ainfo.sample_rate_hz, @intCast(ainfo.sample_size), @intCast(ainfo.channels), is_paused);
                return;
            }
            const info = self.wav_info orelse return;
            self.wav_frame_cursor = @intCast(@min((@as(u64, position_ms) * @as(u64, info.sample_rate_hz)) / 1000, info.frameCount()));
            self.wav_streaming = true;
            seekRing(self, track_id, info.sample_rate_hz, @intCast(info.bits_per_sample), @intCast(info.channels), is_paused);
        }

        pub fn dapStateChanged(raw: ?*anyopaque, app: *const DapMod.DapApp) void {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return));
            if (!self.sd_svc.isMounted()) return;
            self.device_state.dap = .{
                .volume_half_db = -@as(i16, app.dsp_state.volume.attenuationHalfDb()),
                .route = @backingInt(app.out_ctrl.route),
                .amp_mode = @backingInt(app.out_ctrl.amp_mode),
                .eq_preset = @backingInt(app.dsp_state.preset),
                .dac_filter = @backingInt(app.dsp_state.dac_filter),
                .last_track_id = if (app.currentTrack()) |t| t.id else 0,
                .resume_pos_ms = app.position_ms,
            };
            self.device_state.has_dap = true;
            const tid = self.device_state.dap.last_track_id;
            const track_changed = state_coalescer.last_track_id != tid;
            const is_suspended = if (@hasField(DapMod.DapApp, "suspended")) app.suspended else false;
            state_coalescer.last_track_id = tid;
            if (!state_coalescer.shouldFlush(ownerNowMs(self), track_changed or is_suspended)) return;
            if (!self.persistDeviceState()) return;
            if (comptime @hasField(DapMod.DapApp, "lib")) {
                self.favorites.clear();
                for (app.lib.trackSlice()) |*tr| {
                    if (!tr.is_favorite) continue;
                    const p = self.findMusicFile(tr.id) orelse tr.title();
                    _ = self.favorites.add(p) catch {};
                }
            }
            if (self.favorites.encode(&self.favs_io_scratch)) |enc| {
                _ = self.sd_svc.writeFileAtomic(board.sd_storage.dir_state, board.dap_extras.favs_file_name, enc) catch {};
            } else |_| {}
            if (comptime @hasField(DapMod.DapApp, "sheets")) {
                if (app.sheets.bookmarks.dirty) {
                    if (app.sheets.bookmarks.encode(media_scan_mod.bookmarksIoBuf())) |benc| {
                        _ = self.sd_svc.writeFileAtomic(board.sd_storage.dir_state, board.audio_bookmarks.bookmarks_file_name, benc) catch {};
                    } else |_| {}
                }
            }
            if (self.settings_app_ptr) |sapp| self.applySettingsStorage(sapp);
        }

        pub fn wakeMicAdcHardwareFull(self: *Owner) bool {
            if (!comptime @hasField(Owner, "mmio")) return false;
            const gain: u8 = if (@hasField(Owner, "dap_app_ptr") and self.dap_app_ptr != null) self.dap_app_ptr.?.recorder.gain_db else 18;
            const hpf: bool = if (@hasField(Owner, "dap_app_ptr") and self.dap_app_ptr != null) self.dap_app_ptr.?.recorder.hpf_enabled else true;
            const ok = board_controls.powerAndInitMicAdc(self.mmio, gain, hpf);
            if (ok and @hasField(Owner, "adc_woken")) self.adc_woken = true;
            return ok;
        }

        fn flushMicStageToSd(self: *Owner) MicRecordError!void {
            if (!mic_sd_active or mic_stage_len == 0) return;
            if (!comptime (@hasField(Owner, "sd_svc") and @hasDecl(@FieldType(Owner, "sd_svc"), "openTempRandomWriter"))) return;
            const buf = recWavBuf();
            if (mic_stage_len > buf.len) return error.WriteFailed;
            if (@hasDecl(Owner, "rebindIoPtrs")) self.rebindIoPtrs();
            mic_tmp_writer.writeAt(mic_sd_off, buf[0..mic_stage_len]) catch return error.WriteFailed;
            mic_sd_off +|= @intCast(mic_stage_len);
            mic_stage_len = 0;
        }

        pub fn beginMicRecording(self: *Owner) void {
            if (builtin.os.tag == .freestanding) {
                _ = wakeMicAdcHardwareFull(self);
                @import("cpu1_audio_io.zig").MicRxRing.hardware().reset();
            }
            const buf = recWavBuf();
            if (buf.len <= board.dap_extras.wav_header_size) return;
            mic_sd_active = false;
            mic_stage_len = 0;
            mic_sd_off = @intCast(board.dap_extras.wav_header_size);
            mic_tmp_len = 0;
            var max_pcm: u32 = @intCast(buf.len - board.dap_extras.wav_header_size);
            if (comptime (@hasField(Owner, "sd_svc") and @hasDecl(@FieldType(Owner, "sd_svc"), "openTempRandomWriter"))) {
                if (self.sd_svc.isMounted()) {
                    if (@hasDecl(Owner, "rebindIoPtrs")) self.rebindIoPtrs();
                    _ = self.sd_svc.ensureDir(board.dap_extras.recordings_dir) catch {};
                    if (self.sd_svc.openTempRandomWriter(board.dap_extras.recordings_dir)) |tw| {
                        mic_tmp_writer = tw;
                        const tnm = mic_tmp_writer.name();
                        mic_tmp_len = @intCast(@min(tnm.len, mic_tmp_name.len));
                        @memcpy(mic_tmp_name[0..mic_tmp_len], tnm[0..mic_tmp_len]);
                        mic_sd_active = true;
                        max_pcm = mic_stream_max_pcm_bytes;
                    } else |_| {}
                }
            }
            var writer = board.dap_extras.WavClipWriter.init(.{ .sample_rate_hz = 48_000, .channels = 2, .bits_per_sample = 16 }, max_pcm) catch return;
            if (mic_sd_active) {
                var hdr_buf: [board.dap_extras.wav_header_size]u8 = @splat(0);
                var hsink = board.dap_extras.SliceSink{ .buf = &hdr_buf };
                writer.begin(hsink.sink()) catch return;
                if (comptime (@hasField(Owner, "sd_svc") and @hasDecl(@FieldType(Owner, "sd_svc"), "openTempRandomWriter"))) {
                    mic_tmp_writer.writeAt(0, hsink.written()) catch {
                        mic_tmp_writer.abort();
                        mic_sd_active = false;
                        return;
                    };
                }
                self.rec_writer = writer;
                self.rec_written_bytes = board.dap_extras.wav_header_size;
                return;
            }
            var sink = board.dap_extras.SliceSink{ .buf = buf };
            writer.begin(sink.sink()) catch return;
            self.rec_writer = writer;
            self.rec_written_bytes = sink.written().len;
        }

        pub fn appendMicFramesI32(self: *Owner, frames: []const [2]i32) MicRecordError!usize {
            var writer = &(self.rec_writer orelse return error.NotRecording);
            const buf = recWavBuf();
            if (buf.len <= board.dap_extras.wav_header_size) return error.BufferTooSmall;
            if (mic_sd_active) {
                if (mic_stage_len + frames.len * 4 > buf.len or mic_stage_len >= mic_flush_chunk_bytes) try flushMicStageToSd(self);
                const ChunkSink = struct {
                    dst: []u8,
                    len: *usize,
                    fn writeAt(ctx: ?*anyopaque, _: u32, bytes: []const u8) board.dap_extras.WavWriteError!void {
                        const cs: *@This() = @ptrCast(@alignCast(ctx.?));
                        if (cs.len.* + bytes.len > cs.dst.len) return error.BufferTooSmall;
                        @memcpy(cs.dst[cs.len.* .. cs.len.* + bytes.len], bytes);
                        cs.len.* += bytes.len;
                    }
                };
                var cs = ChunkSink{ .dst = buf, .len = &mic_stage_len };
                const added = writer.appendFramesI32(.{ .ctx = @ptrCast(&cs), .writeAt = ChunkSink.writeAt }, frames) catch return error.WriteFailed;
                self.rec_written_bytes = @intCast(board.dap_extras.wav_header_size + writer.data_bytes_written);
                if (mic_stage_len >= mic_flush_chunk_bytes) try flushMicStageToSd(self);
                return added;
            }
            var sink = board.dap_extras.SliceSink{ .buf = buf, .high_water = @min(self.rec_written_bytes, buf.len) };
            const added = writer.appendFramesI32(sink.sink(), frames) catch return error.WriteFailed;
            self.rec_written_bytes = sink.written().len;
            return added;
        }

        pub fn drainCpu1MicRxFrames(self: *Owner, max_frames: usize) usize {
            if (builtin.os.tag != .freestanding or self.rec_writer == null) return 0;
            const mring = @import("cpu1_audio_io.zig").MicRxRing.hardware();
            var batch: [32][2]i32 = undefined;
            var total: usize = 0;
            while (total < max_frames) {
                var n: usize = 0;
                while (n < batch.len and total + n < max_frames) : (n += 1) batch[n] = mring.readStereoFrame() orelse break;
                if (n == 0) break;
                _ = appendMicFramesI32(self, batch[0..n]) catch break;
                if (@hasField(Owner, "mic_rx_pcm_attached")) self.mic_rx_pcm_attached = true;
                total += n;
            }
            return total;
        }

        pub fn finishMicRecording(self: *Owner) MicRecordError!void {
            if (builtin.os.tag == .freestanding) _ = drainCpu1MicRxFrames(self, 512);
            var writer = self.rec_writer orelse return error.NotRecording;
            self.rec_writer = null;
            const written = self.rec_written_bytes;
            self.rec_written_bytes = 0;

            if (mic_sd_active) {
                defer {
                    mic_sd_active = false;
                    mic_stage_len = 0;
                }
                if (comptime (@hasField(Owner, "sd_svc") and @hasDecl(@FieldType(Owner, "sd_svc"), "openTempRandomWriter"))) {
                    errdefer mic_tmp_writer.abort();
                    if (writer.data_bytes_written == 0) return error.NoRxPcmSamples;
                    try flushMicStageToSd(self);
                    var hdr_buf: [board.dap_extras.wav_header_size]u8 = @splat(0);
                    var hsink = board.dap_extras.SliceSink{ .buf = &hdr_buf };
                    _ = writer.finalize(hsink.sink()) catch return error.WriteFailed;
                    if (@hasDecl(Owner, "rebindIoPtrs")) self.rebindIoPtrs();
                    mic_tmp_writer.writeAt(0, hsink.written()) catch return error.WriteFailed;
                    mic_tmp_writer.syncDirEntry() catch return error.WriteFailed;
                    mic_tmp_writer.disarm();
                    var name_buf: [12]u8 = undefined;
                    const next_idx: u16 = self.rec_clip_index +| 1;
                    const fname = board.dap_extras.formatClipName(next_idx, &name_buf) catch return error.WriteFailed;
                    self.sd_svc.commitTempSwap(board.dap_extras.recordings_dir, mic_tmp_name[0..mic_tmp_len], fname, "") catch return error.WriteFailed;
                    self.rec_clip_index = next_idx;
                    self.sd_saves_count +|= 1;
                    return;
                }
            }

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
            const n = if (path.len > 0 and path[0] == '/')
                self.sd_svc.readFile(path, dst) catch blk: {
                    var nbuf: [12]u8 = undefined;
                    break :blk try self.sd_svc.readFileToBuf(board.sd_storage.dir_camera, board.sd_storage.normalizeCameraPhotoName(path, &nbuf), dst);
                }
            else blk: {
                var nbuf: [12]u8 = undefined;
                break :blk try self.sd_svc.readFileToBuf(board.sd_storage.dir_camera, board.sd_storage.normalizeCameraPhotoName(path, &nbuf), dst);
            };
            if (comptime @hasDecl(CameraMod, "gallery_tools")) {
                if (try CameraMod.gallery_tools.decodeEncodedPhoto(ReaderMod, dst, n, camJpegScratchBuf())) |img| {
                    return .{ .pixels = img.pixels, .width = img.width, .height = img.height };
                }
            }
            const hdr = board.sd_storage.parsePgmHeader(dst[0..n]) orelse return error.CorruptState;
            const px_len: usize = @as(usize, hdr.width) * @as(usize, hdr.height);
            if (hdr.data_offset + px_len > n) return error.CorruptState;
            return .{ .pixels = dst[hdr.data_offset .. hdr.data_offset + px_len], .width = hdr.width, .height = hdr.height };
        }

        pub fn cameraDeletePhoto(raw: ?*anyopaque, path: []const u8) anyerror!u32 {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            if (!self.sd_svc.isMounted()) return error.SdNotMounted;
            self.rebindIoPtrs();
            var full_buf: [64]u8 = undefined;
            const full_path = if (path.len > 0 and path[0] == '/') path else blk: {
                var nbuf: [12]u8 = undefined;
                break :blk joinDirAndFile(&full_buf, board.sd_storage.dir_camera, board.sd_storage.normalizeCameraPhotoName(path, &nbuf)) orelse return error.InvalidPath;
            };
            _ = try self.sd_svc.deleteFile(full_path);
            self.sd_photos_count -|= 1;
            self.sd_saves_count +|= 1;
            if (self.runtime_ptr) |rt| if (self.cam_app_ptr) |capp| {
                if (self.settings_app_ptr) |sapp| self.pushStorageToApps(rt, sapp, capp);
                if (self.launcher_app_ptr) |lapp| self.publishMirror(capp, lapp);
            };
            return self.sd_svc.stats.sd_free_kb;
        }

        pub fn reloadBooksLibrary(self: *Owner, reader_app: *ReaderMod.ReaderApp) void {
            BookIndexer.reloadBooksRecursive(self, reader_app);
        }

        pub noinline fn reloadMusicLibrary(self: *Owner, dap_app: *DapMod.DapApp) void {
            MediaScan.reloadMusicLibrary(self, dap_app);
        }

        pub noinline fn dapOpenFilePath(raw: ?*anyopaque, dap_app: *DapMod.DapApp, path: []const u8) bool {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return false));
            return MediaScan.openAudioFilePath(self, dap_app, path);
        }

        pub noinline fn dapSavePlaylist(raw: ?*anyopaque, pl: *const DapMod.library.Playlist) void {
            const self: *Owner = @ptrCast(@alignCast(raw orelse return));
            MediaScan.savePlaylistToM3u(self, pl);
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
                    const slot = @as([*]u8, @ptrFromInt(sdram_cam_thumb_base + loaded * cam_thumb_slot_bytes))[0..cam_thumb_slot_bytes];
                    if (endsWithIgnoreCase(nm, ".JPG")) {
                        const jbuf = camJpegScratchBuf();
                        if (self.sd_svc.readFileToBuf(board.sd_storage.dir_camera, nm, jbuf)) |jn| {
                            if (jn >= 2 and jbuf[0] == 0xFF and jbuf[1] == 0xD8) {
                                if (ReaderMod.cbz_decoder.decodeJpegToGray8(jbuf[0..jn], slot)) |img| {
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
                            if (pgm.header.data_offset + px_len <= pgm.total_bytes) entry.thumbnail = slot[pgm.header.data_offset .. pgm.header.data_offset + px_len];
                        } else |_| {}
                    }
                }
                camera_app.gal.entries[loaded] = entry;
                loaded += 1;
            }
            camera_app.gal.count = loaded;
            if (comptime @hasField(@TypeOf(camera_app.gal), "total_sd_photos")) {
                camera_app.gal.page_offset = 0;
                camera_app.gal.total_sd_photos = @max(items.len, loaded);
            }
            camera_app.gal.next_photo_id = max_id +| 1;
            self.sd_photos_count = @intCast(items.len);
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
    try std.testing.expect(sdram_cam_thumb_base + sdram_cam_thumb_size <= board.linker_contract.sdram_app_assets_cache.base + board.linker_contract.sdram_app_assets_cache.size);
    try std.testing.expect(sdram_epub_scratch_base >= cam_part.base + cam_part.size);
    try std.testing.expectEqual(@as(usize, 0x69C0_0000), sdram_epub_scratch_base);
    try std.testing.expect(sdram_wav_scratch_base >= sdram_epub_scratch_base + sdram_epub_scratch_size);
    try std.testing.expect(sdram_cam_viewer_scratch_base >= sdram_wav_scratch_base + sdram_wav_scratch_size);
    try std.testing.expect(sdram_cam_jpeg_scratch_base >= sdram_rec_wav_base + sdram_rec_wav_size);
    try std.testing.expect(sdram_cam_jpeg_scratch_base + sdram_cam_jpeg_scratch_size <= board.linker_contract.sdram_app_assets_cache.base + board.linker_contract.sdram_app_assets_cache.size);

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

test "RA8FW-2338: readerStateChanged preserves bookmarks and PersistCoalescer debounces rapid writes" {
    var c: PersistCoalescer = .{};
    try std.testing.expect(c.shouldFlush(100, false)); // first flush always commits
    try std.testing.expect(!c.shouldFlush(250, false)); // +150 ms volume/page repeat coalesced
    try std.testing.expect(c.dirty);
    try std.testing.expect(!c.shouldFlush(1900, false));
    try std.testing.expect(c.shouldFlush(2100, false)); // >= 2000 ms flushes cleanly
    try std.testing.expect(!c.dirty);
    try std.testing.expect(c.shouldFlush(2200, true)); // track change / suspend forces immediate flush

    const StubReader = struct {
        pub const Engine = struct { book_id: u64 = 42, current_chapter: u16 = 3, current_page: u32 = 17 };
        pub const Ctrl = struct { engine: Engine = .{} };
        pub const ReaderApp = struct {
            ctrl: Ctrl = .{},
            suspended: bool = false,
            pub fn activeBookPath(_: *const @This()) ?[]const u8 {
                return "/BOOKS/ALICE.EPUB";
            }
        };
    };
    const StubCam = struct {
        pub const gallery = struct {
            pub const max_photos: usize = 8;
            pub const max_path_len: usize = 64;
            pub const CaptureRequest = struct { path: []const u8 = "", timestamp_s: u32 = 0 };
            pub const CaptureError = error{ CaptureUnavailable, SdNotMounted, StorageFull };
        };
        pub const PhotoEntry = struct { id: u32 = 0, path_buf: [64]u8 = @splat(0), path_len: u8 = 0, size_kb: u32 = 0, width: u16 = 0, height: u16 = 0, thumb_w: u16 = 0, thumb_h: u16 = 0, thumbnail: ?[]const u8 = null };
        pub const PhotoPixels = struct { pixels: []const u8, width: u16, height: u16 };
        pub const CameraApp = struct {};
    };
    const StubDap = struct {
        pub const PcmStagingRing = struct {};
        pub const TrackLoadError = error{ LoaderUnavailable, SdNotMounted, TrackNotFound, UnsupportedFormat, BufferTooSmall, IoFailed };
        pub const LoadedTrackInfo = struct {};
        pub const library = struct {
            pub const Codec = enum { wav, flac, aiff, mp3 };
            pub const TrackMeta = struct { id: u32 = 0 };
        };
        pub const DapApp = struct { repeat: enum { off, all, one } = .off };
    };
    const StubOwner = struct {
        sd_svc: struct {
            pub fn isMounted(_: *const @This()) bool {
                return true;
            }
        } = .{},
        device_state: board.device_state.DeviceState = .{},
        last_uptime_ms: u64 = 1000,
        persist_calls: u32 = 0,
        settings_app_ptr: ?*u8 = null,
        pub fn persistDeviceState(self: *@This()) bool {
            self.persist_calls += 1;
            return true;
        }
        pub fn applySettingsStorage(_: *@This(), _: *u8) void {}
    };

    const Hooks = MediaHooks(StubOwner, StubCam, StubDap, StubReader);
    Hooks.resetCoalescerForTest();
    var owner = StubOwner{};
    owner.device_state.has_reader = true;
    owner.device_state.reader.book_id_64 = 42;
    owner.device_state.reader.bookmark_count = 2;
    owner.device_state.reader.bookmarks[0] = 5;
    owner.device_state.reader.bookmarks[1] = 12;

    var rapp = StubReader.ReaderApp{};
    Hooks.readerStateChanged(@ptrCast(&owner), &rapp);
    try std.testing.expectEqual(@as(u32, 1), owner.persist_calls);
    try std.testing.expectEqual(@as(u8, 2), owner.device_state.reader.bookmark_count);
    try std.testing.expectEqual(@as(u16, 5), owner.device_state.reader.bookmarks[0]);
    try std.testing.expectEqual(@as(u16, 12), owner.device_state.reader.bookmarks[1]);

    // Rapid page turn +150 ms later coalesces instead of hitting SD synchronously.
    owner.last_uptime_ms = 1150;
    rapp.ctrl.engine.current_page = 18;
    Hooks.readerStateChanged(@ptrCast(&owner), &rapp);
    try std.testing.expectEqual(@as(u32, 1), owner.persist_calls);
    try std.testing.expectEqual(@as(u16, 18), owner.device_state.reader.page_index);
    try std.testing.expectEqual(@as(u8, 2), owner.device_state.reader.bookmark_count);

    // Suspend forces immediate flush of dirty state.
    rapp.suspended = true;
    Hooks.readerStateChanged(@ptrCast(&owner), &rapp);
    try std.testing.expectEqual(@as(u32, 2), owner.persist_calls);
}

test "AudioStreamWin sliding window tracks large audio file offsets cleanly" {
    var win: AudioStreamWin = .{};
    win.active = true;
    win.track_id = 7;
    win.file_size = 10_000_000;
    win.win_file_off = 0;
    win.win_len = 2 * 1024 * 1024;
    win.setPath("/MUSIC/BIG_FLAC.FLAC");
    try std.testing.expect(win.active);
    try std.testing.expectEqualStrings("/MUSIC/BIG_FLAC.FLAC", win.path());
    try std.testing.expectEqual(@as(u64, 10_000_000), win.file_size);
    win.reset();
    try std.testing.expect(!win.active);
    try std.testing.expectEqual(@as(usize, 0), win.path().len);
}
