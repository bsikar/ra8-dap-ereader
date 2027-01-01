//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap recursive music/audiobook/podcast scanner, .CUE sheet virtualizer,
//! .M3U/.M3U8 playlist loader, album cover art decoder (Floyd-Steinberg gray4),
//! and direct subfolder audio opener for `src/hw_media_hooks.zig`.

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");
const board_controls = @import("hw_board_controls.zig");

const deterministicTrackId = board_controls.deterministicTrackId;
const endsWithIgnoreCase = board_controls.endsWithIgnoreCase;
const joinDirAndFile = board_controls.joinDirAndFile;
const MusicFileRef = board_controls.MusicFileRef;
const wavScratchBuf = board_controls.wavScratchBuf;
const cueSheetPtr = board_controls.cueSheetPtr;

pub const audiobook_min_duration_ms: u32 = 20 * 60 * 1000;

var host_scan_scratch: if (builtin.os.tag == .freestanding) [0]u8 else [128 * 1024]u8 align(16) = undefined;
var host_cue_sheet: if (builtin.os.tag == .freestanding) [0]u8 else board.aiff_cue_parser.CueSheet = undefined;
var scan_open_q_ids: [256]u32 = undefined;

fn scanScratch() []u8 {
    return if (builtin.os.tag == .freestanding) board_controls.scanScratchBuf() else &host_scan_scratch;
}
pub fn bookmarksIoBuf() []u8 {
    return scanScratch()[0..board.audio_bookmarks.max_serialized_bytes];
}
fn scanHdrBuf() []u8 {
    return scanScratch()[4096..6144];
}
fn scanM3uIoBuf() []u8 {
    return scanScratch()[8192..12288];
}
fn scanCueIoBuf() []u8 {
    return scanScratch()[16384..24576];
}
fn scanCoverSidecarBuf() []u8 {
    return scanScratch()[32768..98304];
}
pub const PendingSidecar = struct {
    dir_buf: [64]u8 = @splat(0),
    dir_len: u8 = 0,
    name_buf: [64]u8 = @splat(0),
    name_len: u8 = 0,
    is_cue: bool = true,

    pub fn dir(self: *const PendingSidecar) []const u8 {
        return self.dir_buf[0..self.dir_len];
    }
    pub fn name(self: *const PendingSidecar) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

comptime {
    if (@sizeOf(board.m3u_parser.M3uPlaylist) > 16384)
        @compileError("M3uPlaylist exceeds scanScratch window");
    if (@sizeOf([16]PendingSidecar) > 4096)
        @compileError("PendingSidecar table exceeds scanScratch window");
    if (@sizeOf([16][96]u8) > 4096)
        @compileError("dir_stack exceeds scanScratch window");
}

fn scanM3uPlaylistPtr() *board.m3u_parser.M3uPlaylist {
    const raw = scanScratch()[98304..114688];
    return @ptrCast(@alignCast(raw.ptr));
}
fn scanDirStackPtr() *[16][96]u8 {
    const raw = scanScratch()[114688..118784];
    return @ptrCast(@alignCast(raw.ptr));
}
fn scanSidecarsPtr() *[16]PendingSidecar {
    const raw = scanScratch()[118784..122880];
    return @ptrCast(@alignCast(raw.ptr));
}
fn scanCueSheetPtr() ?*board.aiff_cue_parser.CueSheet {
    return if (builtin.os.tag == .freestanding) cueSheetPtr() else &host_cue_sheet;
}

pub const DecodedCover = struct {
    pixels: []const u8,
    width: u16,
    height: u16,
    stride: u16,
};

pub fn dirName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    return if (slash == 0) "/" else path[0..slash];
}

pub fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

pub fn isAudiobookPath(path: []const u8, filename: []const u8, duration_ms: u32) bool {
    if (std.ascii.startsWithIgnoreCase(path, board.sd_storage.dir_audiobooks) or
        std.ascii.startsWithIgnoreCase(path, board.sd_storage.dir_podcasts))
    {
        return true;
    }
    if (endsWithIgnoreCase(filename, ".M4B")) return true;
    return duration_ms >= audiobook_min_duration_ms;
}

fn copyStrBounded(dst: []u8, src: []const u8) u8 {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

fn trackIdForAudio(dir: []const u8, fname: []const u8, full_path: []const u8) u32 {
    // Keep top-level `/MUSIC/<file>` IDs compatible with existing deterministicTrackId(basename)
    // tests, while hashing full path for subdirectories, audiobooks, and podcasts.
    if (std.ascii.eqlIgnoreCase(dir, board.sd_storage.dir_music)) {
        return deterministicTrackId(fname);
    }
    return deterministicTrackId(full_path);
}

fn resolveCueTrackDurationMs(sheet: *const board.aiff_cue_parser.CueSheet, idx: usize, backing_dur_ms: u32) u32 {
    const tr = &sheet.tracks[idx];
    const start_ms: u32 = @intCast(@min(tr.startMs(), std.math.maxInt(u32)));
    if (idx + 1 < sheet.track_count) {
        const nxt = &sheet.tracks[idx + 1];
        if (nxt.file_index == tr.file_index) {
            const nxt_ms: u32 = @intCast(@min(nxt.startMs(), std.math.maxInt(u32)));
            if (nxt_ms > start_ms) return nxt_ms - start_ms;
        }
    }
    if (backing_dur_ms > start_ms) return backing_dur_ms - start_ms;
    return 180_000;
}

pub fn MediaScanOps(
    comptime Owner: type,
    comptime DapMod: type,
    comptime ReaderMod: type,
) type {
    return struct {
        const SdSvcType = @FieldType(Owner, "sd_svc");
        const has_list_dir = @hasDecl(SdSvcType, "listDir");
        const has_read_range = @hasDecl(SdSvcType, "readFileRange");
        const has_read_file = @hasDecl(SdSvcType, "readFile");

        fn findRefByPathOrBase(self: *const Owner, query: []const u8) ?usize {
            const qbase = baseName(query);
            for (self.music_files[0..self.music_file_count], 0..) |*mf, i| {
                const p = mf.name();
                if (std.ascii.eqlIgnoreCase(p, query) or std.ascii.eqlIgnoreCase(baseName(p), qbase)) {
                    return i;
                }
            }
            return null;
        }

        fn readSmallHeader(self: *Owner, full_path: []const u8, dst: []u8) usize {
            if (comptime has_read_range) {
                if (self.sd_svc.readFileRange(full_path, 0, dst)) |got| return got else |_| {}
            }
            if (comptime has_read_file) {
                if (self.sd_svc.readFile(full_path, dst)) |got| return got else |_| {}
            }
            return 0;
        }

        noinline fn registerAudioFile(
            self: *Owner,
            dap_app: *DapMod.DapApp,
            dir: []const u8,
            fname: []const u8,
            file_size: u64,
        ) ?u32 {
            const codec_opt = DapMod.tag_parser.codecFromFilename(fname);
            if (codec_opt == null) return null;

            var pbuf: [96]u8 = undefined;
            const full_path = joinDirAndFile(&pbuf, dir, fname) orelse return null;
            const tid = trackIdForAudio(dir, fname, full_path);

            // Parse header metadata when SD range read is available.
            const hdr_len = readSmallHeader(self, full_path, scanHdrBuf());
            var tags = DapMod.tag_parser.parseAudioHeader(fname, dir, scanHdrBuf()[0..hdr_len], file_size);
            if (tags.codec == .flac and codec_opt.? != .flac and hdr_len < 4) tags.codec = codec_opt.?;

            const is_ab = isAudiobookPath(full_path, fname, tags.duration_ms);
            const spec = tags.toTrackSpec(tid, dir, is_ab);

            // Store MusicFileRef (deduplicated by track_id).
            var existing_idx: ?usize = null;
            for (self.music_files[0..self.music_file_count], 0..) |*mf, i| {
                if (mf.track_id == tid) {
                    existing_idx = i;
                    break;
                }
            }
            if (existing_idx == null and self.music_file_count < self.music_files.len) {
                var ref = MusicFileRef{
                    .track_id = tid,
                    .file_size = @intCast(@min(file_size, std.math.maxInt(u32))),
                };
                // Store full path when not flat in `/MUSIC`, or full path always (dapLoadTrack handles both).
                const store_path = if (std.ascii.eqlIgnoreCase(dir, board.sd_storage.dir_music)) fname else full_path;
                ref.name_len = copyStrBounded(&ref.name_buf, store_path);
                self.music_files[self.music_file_count] = ref;
                self.music_file_count += 1;
            }

            if (dap_app.lib.findTrack(tid) == null) {
                dap_app.lib.addTrack(spec) catch {};
            }
            return tid;
        }

        noinline fn processCueSidecar(
            self: *Owner,
            dap_app: *DapMod.DapApp,
            sidecar: *const PendingSidecar,
            cue_id: u16,
            scratch_sheet: *board.aiff_cue_parser.CueSheet,
        ) bool {
            var pbuf: [96]u8 = undefined;
            const cue_path = joinDirAndFile(&pbuf, sidecar.dir(), sidecar.name()) orelse return false;
            const cn: usize = blk: {
                if (comptime has_read_file) {
                    if (self.sd_svc.readFile(cue_path, scanCueIoBuf())) |got| break :blk got else |_| {}
                }
                const dst = wavScratchBuf();
                if (dst.len > 0) {
                    if (self.sd_svc.readFileToBuf(sidecar.dir(), sidecar.name(), dst)) |got| {
                        const take = @min(got, scanCueIoBuf().len);
                        @memcpy(scanCueIoBuf()[0..take], dst[0..take]);
                        break :blk take;
                    } else |_| {}
                }
                break :blk 0;
            };
            if (cn == 0) return false;
            board.aiff_cue_parser.parseCueSheet(scanCueIoBuf()[0..cn], scratch_sheet) catch return false;
            if (scratch_sheet.track_count == 0) return false;

            var virtual_ids: [DapMod.library.max_cue_tracks]u32 = @splat(0);
            var v_count: usize = 0;

            for (0..scratch_sheet.track_count) |ti| {
                if (v_count >= virtual_ids.len) break;
                const ctr = &scratch_sheet.tracks[ti];
                const file_name = if (ctr.file_index < scratch_sheet.file_count)
                    scratch_sheet.files[ctr.file_index].slice()
                else
                    "";
                if (file_name.len == 0) continue;

                var target_pbuf: [96]u8 = undefined;
                const target_full = joinDirAndFile(&target_pbuf, sidecar.dir(), baseName(file_name)) orelse continue;

                // Match backing container metadata if already scanned.
                var backing_codec = DapMod.tag_parser.codecFromFilename(file_name) orelse .flac;
                var backing_sr: u32 = 44_100;
                var backing_bits: u8 = 16;
                var backing_dur_ms: u32 = 0;
                var backing_tid: ?u32 = null;
                if (findRefByPathOrBase(self, target_full)) |ri| {
                    backing_tid = self.music_files[ri].track_id;
                    if (dap_app.lib.findTrack(backing_tid.?)) |bt| {
                        backing_codec = bt.codec;
                        backing_sr = bt.sample_rate_hz;
                        backing_bits = bt.bit_depth;
                        backing_dur_ms = bt.duration_ms;
                    }
                }

                const start_ms: u32 = @intCast(@min(ctr.startMs(), std.math.maxInt(u32)));
                const dur_ms = resolveCueTrackDurationMs(scratch_sheet, ti, backing_dur_ms);
                const end_ms = start_ms +| dur_ms;

                var id_seed_buf: [112]u8 = undefined;
                const id_seed = std.fmt.bufPrint(&id_seed_buf, "{s}#{d}", .{ cue_path, ctr.number }) catch cue_path;
                const vtid = deterministicTrackId(id_seed);

                if (self.music_file_count < self.music_files.len) {
                    var vref = MusicFileRef{
                        .track_id = vtid,
                        .cue_offset_ms = start_ms,
                        .cue_end_ms = end_ms,
                    };
                    const backing_store = if (std.ascii.eqlIgnoreCase(sidecar.dir(), board.sd_storage.dir_music))
                        baseName(file_name)
                    else
                        target_full;
                    vref.name_len = copyStrBounded(&vref.name_buf, backing_store);
                    self.music_files[self.music_file_count] = vref;
                    self.music_file_count += 1;
                }

                const t_title = if (ctr.title.slice().len > 0) ctr.title.slice() else sidecar.name();
                const t_artist = if (ctr.performer.slice().len > 0)
                    ctr.performer.slice()
                else if (scratch_sheet.performer.slice().len > 0)
                    scratch_sheet.performer.slice()
                else
                    "Unknown Artist";
                const t_album = if (scratch_sheet.title.slice().len > 0) scratch_sheet.title.slice() else sidecar.name();

                dap_app.lib.addTrack(.{
                    .id = vtid,
                    .title = t_title,
                    .artist = t_artist,
                    .album = t_album,
                    .folder = sidecar.dir(),
                    .codec = backing_codec,
                    .sample_rate_hz = backing_sr,
                    .bit_depth = backing_bits,
                    .duration_ms = dur_ms,
                    .track_no = ctr.number,
                    .cue_offset_ms = start_ms,
                    .cue_end_ms = end_ms,
                }) catch continue;
                virtual_ids[v_count] = vtid;
                v_count += 1;

                // Hide duplicate raw backing container from the library track list once virtualized.
                if (ti == 0 and backing_tid != null) {
                    removeTrackById(&dap_app.lib, backing_tid.?);
                }
            }

            if (v_count == 0) return false;
            const sheet_title = if (scratch_sheet.title.slice().len > 0) scratch_sheet.title.slice() else sidecar.name();
            dap_app.lib.addCueSheet(cue_id, sheet_title, cue_path, virtual_ids[0..v_count]) catch return false;
            return true;
        }

        fn removeTrackById(lib: *DapMod.library.MusicLibrary, tid: u32) void {
            const slice = lib.trackSliceMut();
            for (slice, 0..) |*t, i| {
                if (t.id == tid) {
                    var j = i;
                    while (j + 1 < slice.len) : (j += 1) slice[j] = slice[j + 1];
                    lib.track_count -= 1;
                    return;
                }
            }
        }

        noinline fn processM3uSidecar(
            self: *Owner,
            dap_app: *DapMod.DapApp,
            sidecar: *const PendingSidecar,
            pl_id: u16,
        ) void {
            var pbuf: [96]u8 = undefined;
            const m3u_path = joinDirAndFile(&pbuf, sidecar.dir(), sidecar.name()) orelse return;
            const rn: usize = blk: {
                if (comptime has_read_file) {
                    if (self.sd_svc.readFile(m3u_path, scanM3uIoBuf())) |got| break :blk got else |_| {}
                }
                if (self.sd_svc.readFileToBuf(sidecar.dir(), sidecar.name(), scanM3uIoBuf())) |got| break :blk got else |_| {}
                break :blk 0;
            };
            if (rn == 0) return;
            const parsed = scanM3uPlaylistPtr();
            parsed.count = 0;
            parsed.is_extended = false;
            const cnt = board.m3u_parser.parseM3u(scanM3uIoBuf()[0..rn], sidecar.dir(), parsed);
            if (cnt == 0) return;

            const dot = std.mem.lastIndexOfScalar(u8, sidecar.name(), '.') orelse sidecar.name().len;
            const pl_name = if (dot > 0) sidecar.name()[0..dot] else sidecar.name();
            const pl = dap_app.lib.createPlaylist(pl_id, pl_name) catch return;
            for (parsed.slice()) |*ent| {
                if (findRefByPathOrBase(self, ent.path())) |ri| {
                    pl.appendTrack(self.music_files[ri].track_id) catch break;
                }
            }
        }

        pub noinline fn reloadMusicLibrary(self: *Owner, dap_app: *DapMod.DapApp) void {
            self.music_file_count = 0;
            dap_app.lib.clearTracks();
            dap_app.lib.clearCueSheets();
            dap_app.lib.clearPlaylists();

            const sidecars = scanSidecarsPtr();
            var sidecar_count: usize = 0;

            const roots = [_][]const u8{
                board.sd_storage.dir_music,
                board.sd_storage.dir_audiobooks,
                board.sd_storage.dir_podcasts,
            };

            if (comptime has_list_dir) {
                const dir_stack = scanDirStackPtr();
                var dir_lens: [16]u8 = @splat(0);
                var sp: usize = 0;
                for (roots) |r| {
                    if (sp < dir_stack.len) {
                        dir_lens[sp] = copyStrBounded(&dir_stack[sp], r);
                        sp += 1;
                    }
                }
                while (sp > 0) {
                    sp -= 1;
                    var cur_dir_buf: [96]u8 = undefined;
                    const cur_len = dir_lens[sp];
                    @memcpy(cur_dir_buf[0..cur_len], dir_stack[sp][0..cur_len]);
                    const cur_dir = cur_dir_buf[0..cur_len];
                    const items = self.sd_svc.listDir(cur_dir, &self.dir_entries_scratch) catch continue;
                    for (items) |*it| {
                        const nm = it.name();
                        if (nm.len == 0 or nm[0] == '.') continue;
                        if (it.is_dir) {
                            if (sp < dir_stack.len) {
                                var sub_buf: [96]u8 = undefined;
                                if (joinDirAndFile(&sub_buf, cur_dir, nm)) |sub| {
                                    dir_lens[sp] = copyStrBounded(&dir_stack[sp], sub);
                                    sp += 1;
                                }
                            }
                            continue;
                        }
                        if (endsWithIgnoreCase(nm, ".CUE") or endsWithIgnoreCase(nm, ".M3U") or endsWithIgnoreCase(nm, ".M3U8")) {
                            if (sidecar_count < sidecars.len) {
                                var sc = PendingSidecar{ .is_cue = endsWithIgnoreCase(nm, ".CUE") };
                                sc.dir_len = copyStrBounded(&sc.dir_buf, cur_dir);
                                sc.name_len = copyStrBounded(&sc.name_buf, nm);
                                sidecars[sidecar_count] = sc;
                                sidecar_count += 1;
                            }
                            continue;
                        }
                        _ = registerAudioFile(self, dap_app, cur_dir, nm, it.file_size);
                    }
                }
            } else {
                const items = self.sd_svc.listMusic(&self.dir_entries_scratch) catch {
                    self.sd_music_count = 0;
                    return;
                };
                for (items) |*it| {
                    const nm = it.name();
                    if (endsWithIgnoreCase(nm, ".CUE") or endsWithIgnoreCase(nm, ".M3U") or endsWithIgnoreCase(nm, ".M3U8")) {
                        if (sidecar_count < sidecars.len) {
                            var sc = PendingSidecar{ .is_cue = endsWithIgnoreCase(nm, ".CUE") };
                            sc.dir_len = copyStrBounded(&sc.dir_buf, board.sd_storage.dir_music);
                            sc.name_len = copyStrBounded(&sc.name_buf, nm);
                            sidecars[sidecar_count] = sc;
                            sidecar_count += 1;
                        }
                        continue;
                    }
                    _ = registerAudioFile(self, dap_app, board.sd_storage.dir_music, nm, it.file_size);
                }
            }

            // Process CUE sheets into virtual tracks + registered CueSheets (RA8FW-2361).
            var next_cue_id: u16 = 1;
            var next_pl_id: u16 = 1;
            const sheet_ptr_opt = scanCueSheetPtr();
            for (sidecars[0..sidecar_count]) |*sc| {
                if (sc.is_cue) {
                    if (sheet_ptr_opt) |sheet_ptr| {
                        if (processCueSidecar(self, dap_app, sc, next_cue_id, sheet_ptr)) {
                            next_cue_id +|= 1;
                        }
                    }
                } else {
                    processM3uSidecar(self, dap_app, sc, next_pl_id);
                    next_pl_id +|= 1;
                }
            }

            // Sync persisted favorites & audiobook resume bookmarks onto library tracks.
            for (dap_app.lib.trackSliceMut()) |*tr| {
                if (dap_app.sheets.bookmarks.findResume(tr.id)) |bm| {
                    tr.resume_position_ms = if (tr.duration_ms > 0) @min(bm.position_ms, tr.duration_ms) else bm.position_ms;
                    tr.chapter_index = bm.chapter_index;
                }
                if (comptime @hasField(Owner, "favorites")) {
                    if (self.findMusicFile(tr.id)) |mf_path| {
                        if (self.favorites.contains(mf_path) or self.favorites.contains(baseName(mf_path))) {
                            tr.is_favorite = true;
                        }
                    }
                }
            }

            self.sd_music_count = @intCast(@min(dap_app.lib.track_count, std.math.maxInt(u16)));
            dap_app.selected_index = 0;
            dap_app.lib_nav.resetAll();
            dap_app.lib_page_offset = 0;
            dap_app.dirty_refresh = .quality_gc16;
        }

        /// Direct subfolder/overflow audio open from Files Explorer (RA8FW-2373):
        /// registers `full_path` and its directory siblings, queuing the folder starting at `full_path`.
        pub noinline fn openAudioFilePath(self: *Owner, dap_app: *DapMod.DapApp, full_path: []const u8) bool {
            if (!self.sd_svc.isMounted() or full_path.len == 0) return false;
            self.rebindIoPtrs();

            const dir = dirName(full_path);
            const target_base = baseName(full_path);
            const q_ids = &scan_open_q_ids;
            var q_len: usize = 0;
            var target_idx: ?usize = null;

            if (comptime has_list_dir) {
                if (self.sd_svc.listDir(dir, &self.dir_entries_scratch)) |items| {
                    for (items) |*it| {
                        if (it.is_dir or q_len >= q_ids.len) continue;
                        const nm = it.name();
                        if (DapMod.tag_parser.codecFromFilename(nm) == null) continue;
                        if (registerAudioFile(self, dap_app, dir, nm, it.file_size)) |tid| {
                            if (std.ascii.eqlIgnoreCase(nm, target_base)) target_idx = q_len;
                            q_ids[q_len] = tid;
                            q_len += 1;
                        }
                    }
                } else |_| {}
            }

            if (target_idx == null) {
                if (registerAudioFile(self, dap_app, dir, target_base, 0)) |tid| {
                    if (q_len < q_ids.len) {
                        target_idx = q_len;
                        q_ids[q_len] = tid;
                        q_len += 1;
                    }
                }
            }

            if (q_len == 0) return false;
            self.sd_music_count = @intCast(@min(dap_app.lib.track_count, std.math.maxInt(u16)));
            dap_app.loadQueueAndPlay(q_ids[0..q_len], target_idx orelse 0);
            return true;
        }

        /// Decodes embedded cover art (FLAC PICTURE / ID3v2 APIC / MP4 covr) or sibling
        /// folder `cover.jpg` / `folder.jpg` into Floyd-Steinberg dithered `gray4` (RA8FW-2362).
        pub noinline fn decodeCoverArtForTrack(self: *Owner, full_path: []const u8, file_bytes: []const u8) ?DecodedCover {
            const art_dst = board_controls.coverArtBuf();
            const dec_dst = board_controls.coverDecodeBuf();
            if (art_dst.len == 0 or dec_dst.len == 0) return null;

            var art_opt = board.cover_art_decoder.extractEmbeddedArt(file_bytes);
            if (art_opt == null and (comptime has_read_file)) {
                const dir = dirName(full_path);
                const candidates = [_][]const u8{
                    "cover.jpg", "folder.jpg", "cover.jpeg", "folder.jpeg", "album.jpg", "cover.pgm",
                };
                for (candidates) |cand| {
                    var cpath: [96]u8 = undefined;
                    const cp = joinDirAndFile(&cpath, dir, cand) orelse continue;
                    if (self.sd_svc.readFile(cp, scanCoverSidecarBuf())) |got| {
                        const fmt = board.cover_art_decoder.detectImageFormat(scanCoverSidecarBuf()[0..got]);
                        if (fmt != .unknown) {
                            art_opt = .{ .format = fmt, .bytes = scanCoverSidecarBuf()[0..got] };
                            break;
                        }
                    } else |_| {}
                }
            }

            const art = art_opt orelse return null;
            var src_gray: []const u8 = &.{};
            var src_w: u16 = 0;
            var src_h: u16 = 0;
            switch (art.format) {
                .jpeg => {
                    if (comptime @hasDecl(ReaderMod, "cbz_decoder")) {
                        if (ReaderMod.cbz_decoder.decodeJpegToGray8(art.bytes, dec_dst)) |img| {
                            src_gray = img.pixels;
                            src_w = img.width;
                            src_h = img.height;
                        } else |_| return null;
                    } else return null;
                },
                .pgm => {
                    const hdr = board.sd_storage.parsePgmHeader(art.bytes) orelse return null;
                    const px_len: usize = @as(usize, hdr.width) * @as(usize, hdr.height);
                    if (hdr.data_offset + px_len > art.bytes.len) return null;
                    src_gray = art.bytes[hdr.data_offset .. hdr.data_offset + px_len];
                    src_w = hdr.width;
                    src_h = hdr.height;
                },
                .png => {
                    if (comptime @hasDecl(ReaderMod, "img_png_decode")) {
                        if (ReaderMod.img_png_decode.decodePngToGray8(art.bytes, dec_dst)) |img| {
                            src_gray = img.pixels;
                            src_w = img.width;
                            src_h = img.height;
                        } else |_| return null;
                    } else return null;
                },
                .unknown => return null,
            }

            const cov = board.cover_art_decoder.downscaleAndDitherFloydSteinberg(
                src_gray,
                src_w,
                src_h,
                320,
                320,
                art_dst,
            ) orelse return null;
            return .{
                .pixels = cov.pixels_gray4,
                .width = cov.width,
                .height = cov.height,
                .stride = cov.stride_bytes,
            };
        }

        pub noinline fn savePlaylistToM3u(self: *Owner, pl: *const DapMod.library.Playlist) void {
            if (!self.sd_svc.isMounted() or pl.track_count == 0) return;
            var items: [DapMod.library.max_playlist_entries]board.m3u_parser.FormatItem = undefined;
            var n: usize = 0;
            for (pl.tracks()) |tid| {
                const p = self.findMusicFile(tid) orelse continue;
                items[n] = .{ .path = p };
                n += 1;
            }
            if (n == 0) return;
            const enc = board.m3u_parser.formatM3u(items[0..n], scanM3uIoBuf()) catch return;
            var fname_buf: [16]u8 = undefined;
            const fname = std.fmt.bufPrint(&fname_buf, "PL_{d:0>3}.M3U", .{pl.id % 1000}) catch return;
            self.rebindIoPtrs();
            _ = self.sd_svc.writeFileAtomic(board.sd_storage.dir_music, fname, enc) catch {};
        }
    };
}

test "hw_media_scan path helpers and audiobook heuristics work cleanly" {
    try std.testing.expectEqualStrings("/MUSIC/Jazz", dirName("/MUSIC/Jazz/01.flac"));
    try std.testing.expectEqualStrings("01.flac", baseName("/MUSIC/Jazz/01.flac"));
    try std.testing.expect(isAudiobookPath("/AUDIOBOOKS/Dune/ch1.mp3", "ch1.mp3", 60_000));
    try std.testing.expect(isAudiobookPath("/PODCASTS/ep42.mp3", "ep42.mp3", 60_000));
    try std.testing.expect(isAudiobookPath("/MUSIC/book.m4b", "book.m4b", 60_000));
    try std.testing.expect(isAudiobookPath("/MUSIC/long_talk.mp3", "long_talk.mp3", 25 * 60 * 1000));
    try std.testing.expect(!isAudiobookPath("/MUSIC/song.flac", "song.flac", 240_000));
}
