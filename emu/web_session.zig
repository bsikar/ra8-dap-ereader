//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Thread-safe live dual-core Virtual Handheld web session engine for
//! `bsikar/ra8-dap-ereader` on `ra8-emulator` (`ra8p1` + `parts/board.zig`).
//!
//! Hosts CPU0 (Cortex-M85) + optional CPU1 (Cortex-M33), lock-stepped simulation
//! pumping, `TT21100` touch injection (`0..1071 x 0..1447`), full `parts/board_controls.zig`
//! forwarding, `ED060KHE` generation-tracked 4-bit grayscale PNG encoding (`web_png.zig`),
//! live `SSIE1` stereo `i16` PCM ring tapping (`web_audio.zig`), traversal-safe
//! virtual FAT32 microSD upload/listing (`web_sd.zig`), and JSON status/telemetry
//! serialization (`web_session_json.zig`).
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("parts");
const e2e_boot = @import("e2e_boot.zig");
const web_audio = @import("web_audio.zig");
const web_png = @import("web_png.zig");
const web_sd = @import("web_sd.zig");
const web_session_json = @import("web_session_json.zig");

const pins = board.pins;
const cp = ra8.board.custom_part;
const ssie = ra8.chip.periph.ssie;

pub const max_elf_bytes = web_session_json.max_elf_bytes;
pub const max_cam_image_bytes: usize = 8 * 1024 * 1024;
pub const max_sd_file_bytes: usize = web_sd.max_sd_file_bytes;
pub const max_sd_path_len: usize = web_sd.max_sd_path_len;
pub const max_elf_name_len = web_session_json.max_elf_name_len;
pub const panel_width = web_session_json.panel_width;
pub const panel_height = web_session_json.panel_height;
pub const audio_ring_frames = web_audio.audio_ring_frames;

pub const validateSdRelPath = web_sd.validateSdRelPath;
pub const writeJsonEscaped = web_sd.writeJsonEscaped;
pub const StreamReadError = web_sd.StreamReadError;
pub const StreamReadFn = web_sd.StreamReadFn;

pub const ElfSlot = web_session_json.ElfSlot;
pub const TouchAction = web_session_json.TouchAction;
pub const Options = web_session_json.Options;
pub const AudioChunk = web_audio.AudioChunk;
pub const FrameResult = web_session_json.FrameResult;
pub const EventState = web_session_json.EventState;
pub const SessionError = web_session_json.SessionError;
pub const validateElfBytes = web_session_json.validateElfBytes;

const AudioTapRing = web_audio.AudioTapRing;
const readBoundedFileAlloc = web_session_json.readBoundedFileAlloc;

pub const WebSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,

    registry: *ra8.board.BoardRegistry,
    opened: ?ra8.session.harness.Harness = null,
    cpu1: *ra8.session.cpu1.bringup.Cpu1,
    audio_tap: *AudioTapRing,

    cpu1_loaded: bool = false,
    cpu0_started: bool = false,
    cpu0_is_fallback: bool = true,
    paused: bool = false,
    boot_generation: u32 = 0,
    total_steps: u64 = 0,

    cpu0_elf_bytes: ?[]u8 = null,
    cpu0_name_buf: [max_elf_name_len]u8 = @splat(0),
    cpu0_name_len: usize = 0,

    cpu1_elf_bytes: ?[]u8 = null,
    cpu1_name_buf: [max_elf_name_len]u8 = @splat(0),
    cpu1_name_len: usize = 0,

    sd_image_path: ?[]u8 = null,
    sd_writable: bool = false,
    sd_new_label_buf: [11]u8 = @splat(0),
    sd_new_label_len: usize = 0,
    initial_sd_loaded: bool = false,
    sd_upload_mutex: std.Io.Mutex = .init,
    disk_sd: ?*web_sd.DiskCard = null,
    cam_image_bytes: ?[]u8 = null,

    cpu0_insns_per_ms: u64 = 250_000,
    cpu1_insns_per_ms: u64 = 20_000,
    tick_ms: u32 = 10,
    png_compression: web_png.Compression = .fast,

    /// Create and boot a thread-safe live `WebSession` (heap-pinned so internal
    /// `Cpu1` and `SSIE1` audio tap pointers remain stable across threads).
    pub fn init(allocator: std.mem.Allocator, opts: Options) !*WebSession {
        var reg: ?*ra8.board.BoardRegistry = try allocator.create(ra8.board.BoardRegistry);
        errdefer if (reg) |r| allocator.destroy(r);
        reg.?.* = ra8.board.BoardRegistry.init();
        try board.register(reg.?);

        var cpu1: ?*ra8.session.cpu1.bringup.Cpu1 = try allocator.create(ra8.session.cpu1.bringup.Cpu1);
        errdefer if (cpu1) |c| allocator.destroy(c);
        cpu1.?.* = .{};

        var tap: ?*AudioTapRing = try allocator.create(AudioTapRing);
        errdefer if (tap) |t| allocator.destroy(t);
        tap.?.* = .{};

        const self = try allocator.create(WebSession);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = opts.io,
            .registry = reg.?,
            .cpu1 = cpu1.?,
            .audio_tap = tap.?,
            .paused = opts.paused,
            .cpu0_insns_per_ms = @max(opts.cpu0_insns_per_ms, 1),
            .cpu1_insns_per_ms = opts.cpu1_insns_per_ms,
            .tick_ms = @max(opts.tick_ms, 1),
            .png_compression = opts.png_compression,
            .sd_writable = opts.sd_writable,
        };
        // Ownership transferred to `self`; `deinitInner()` is now sole owner.
        reg = null;
        cpu1 = null;
        tap = null;
        errdefer self.deinitInner();

        if (opts.sd_image_path) |p| {
            self.sd_image_path = try allocator.dupe(u8, p);
        }
        if (opts.sd_new_spec) |spec| {
            const raw_label = if (std.mem.indexOfScalar(u8, spec, ':')) |c| spec[c + 1 ..] else "EREADER";
            const label = if (raw_label.len > 0) raw_label else "EREADER";
            const n = @min(label.len, self.sd_new_label_buf.len);
            @memcpy(self.sd_new_label_buf[0..n], label[0..n]);
            self.sd_new_label_len = n;
        }
        if (opts.cam_image_path) |cp_path| {
            self.cam_image_bytes = try readBoundedFileAlloc(allocator, opts.io, cp_path, max_cam_image_bytes);
        }

        if (opts.cpu0_elf) |bytes| {
            try validateElfBytes(bytes);
            self.cpu0_elf_bytes = try allocator.dupe(u8, bytes);
            self.setNameBuf(.cpu0, opts.cpu0_name);
        } else if (opts.cpu0_elf_path) |p| {
            var raw: ?[]u8 = try readBoundedFileAlloc(allocator, opts.io, p, max_elf_bytes);
            errdefer if (raw) |r| allocator.free(r);
            try validateElfBytes(raw.?);
            self.cpu0_elf_bytes = raw.?;
            raw = null;
            self.setNameBuf(.cpu0, std.fs.path.basename(p));
        }

        if (opts.cpu1_elf) |bytes| {
            try validateElfBytes(bytes);
            self.cpu1_elf_bytes = try allocator.dupe(u8, bytes);
            self.setNameBuf(.cpu1, opts.cpu1_name);
        } else if (opts.cpu1_elf_path) |p| {
            var raw: ?[]u8 = try readBoundedFileAlloc(allocator, opts.io, p, max_elf_bytes);
            errdefer if (raw) |r| allocator.free(r);
            try validateElfBytes(raw.?);
            self.cpu1_elf_bytes = raw.?;
            raw = null;
            self.setNameBuf(.cpu1, std.fs.path.basename(p));
        }

        if (self.sd_image_path) |p| {
            if (self.sd_new_label_len > 0) {
                const label = self.sd_new_label_buf[0..self.sd_new_label_len];
                self.disk_sd = web_sd.DiskCard.open(allocator, opts.io, p, true) catch |open_err| switch (open_err) {
                    error.FileNotFound => try web_sd.DiskCard.createSparseFat32(allocator, opts.io, p, 64 * 1024 * 1024, label),
                    else => return open_err,
                };
                try web_sd.formatStoreFat32(self.disk_sd.?.store(), label);
                self.disk_sd.?.sync();
                self.sd_writable = true;
            } else {
                self.disk_sd = try web_sd.DiskCard.open(allocator, opts.io, p, opts.sd_writable);
            }
        }
        try self.rebootLocked();
        return self;
    }

    pub fn deinit(self: *WebSession) void {
        const allocator = self.allocator;
        self.deinitInner();
        allocator.destroy(self);
    }

    fn deinitInner(self: *WebSession) void {
        self.syncSdToHostLocked();
        self.closeLiveLocked();
        if (self.disk_sd) |dc| {
            dc.deinit();
            self.disk_sd = null;
        }
        if (self.cpu0_elf_bytes) |b| self.allocator.free(b);
        if (self.cpu1_elf_bytes) |b| self.allocator.free(b);
        if (self.sd_image_path) |p| self.allocator.free(p);
        if (self.cam_image_bytes) |b| self.allocator.free(b);
        self.allocator.destroy(self.audio_tap);
        self.allocator.destroy(self.cpu1);
        self.allocator.destroy(self.registry);
    }

    /// Validate (`\x7fELF`, <= 16 MiB) and store an ELF image for CPU0 or CPU1.
    /// When `reboot_now` is true, immediately reboots the virtual handheld with
    /// the stored ELF(s) while preserving the virtual microSD volume.
    pub fn loadElf(
        self: *WebSession,
        slot: ElfSlot,
        name: []const u8,
        bytes: []const u8,
        reboot_now: bool,
    ) !void {
        try validateElfBytes(bytes);
        var dup: ?[]u8 = try self.allocator.dupe(u8, bytes);
        errdefer if (dup) |b| self.allocator.free(b);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const elf_slot = switch (slot) {
            .cpu0 => &self.cpu0_elf_bytes,
            .cpu1 => &self.cpu1_elf_bytes,
        };
        const old_bytes = elf_slot.*;
        var old_name_buf: [max_elf_name_len]u8 = undefined;
        const old_name = switch (slot) {
            .cpu0 => self.cpu0Name(),
            .cpu1 => self.cpu1Name(),
        };
        @memcpy(old_name_buf[0..old_name.len], old_name);

        const default_name = switch (slot) {
            .cpu0 => "cpu0.elf",
            .cpu1 => "cpu1.elf",
        };
        elf_slot.* = dup.?;
        self.setNameBuf(slot, if (name.len > 0) name else default_name);

        if (reboot_now) {
            self.rebootLocked() catch |err| {
                elf_slot.* = old_bytes;
                self.setNameBuf(slot, old_name_buf[0..old_name.len]);
                if (self.opened == null) self.rebootLocked() catch {};
                return err;
            };
        }
        dup = null;
        if (old_bytes) |old| self.allocator.free(old);
    }

    /// Cold-reboot the virtual handheld with the currently stored CPU0/CPU1 ELFs,
    /// preserving the virtual microSD card contents across reboots.
    pub fn reboot(self: *WebSession) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.rebootLocked();
    }

    pub fn setPaused(self: *WebSession, paused: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.paused = paused;
    }

    pub fn isPaused(self: *WebSession) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.paused;
    }

    /// Advance the dual-core emulator by `ms` virtual milliseconds (chunked in
    /// lock-stepped slices so CPU0 and CPU1 stay tightly synchronized). Returns
    /// `false` if currently paused or `ms == 0`.
    pub fn stepMs(self: *WebSession, ms: u32) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.paused or ms == 0) return false;
        try self.stepMsUnlocked(ms);
        return true;
    }

    /// Execute one default simulation tick (`Options.tick_ms`, default 10 ms).
    pub fn tick(self: *WebSession) !bool {
        return self.stepMs(self.tick_ms);
    }

    /// Inject a raw touch event on `0..1071 x 0..1447` (`TT21100` model) for contact `id` (`0..9`).
    pub fn injectTouchId(self: *WebSession, id: u8, action: TouchAction, x: u16, y: u16, pressure: u8) !void {
        if (id >= board.ics.tt21100.max_contacts or x >= panel_width or y >= panel_height) return error.InvalidTouchCoords;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.injectTouchLocked(id, action, x, y, pressure);
    }

    /// Inject a raw touch event on `0..1071 x 0..1447` (`TT21100` model, contact `id = 0`).
    pub fn injectTouch(self: *WebSession, action: TouchAction, x: u16, y: u16, pressure: u8) !void {
        return self.injectTouchId(0, action, x, y, pressure);
    }

    pub fn touchDown(self: *WebSession, x: u16, y: u16) !void {
        return self.injectTouchId(0, .down, x, y, 200);
    }

    pub fn touchMove(self: *WebSession, x: u16, y: u16) !void {
        return self.injectTouchId(0, .move, x, y, 200);
    }

    pub fn touchUp(self: *WebSession, x: u16, y: u16) !void {
        return self.injectTouchId(0, .up, x, y, 0);
    }

    /// Perform a press + bounded hold/drain + release tap at `(x, y)` on contact `id`.
    pub fn touchTapId(self: *WebSession, id: u8, x: u16, y: u16, hold_ms: u32) !void {
        if (id >= board.ics.tt21100.max_contacts or x >= panel_width or y >= panel_height) return error.InvalidTouchCoords;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const st = try self.stateLocked();
        try self.injectTouchLocked(id, .down, x, y, 200);

        if (!self.paused) {
            const target_ms = @min(@max(hold_ms, self.tick_ms), 500);
            var elapsed: u32 = 0;
            while (elapsed < target_ms) : (elapsed += self.tick_ms) {
                try self.stepMsUnlocked(self.tick_ms);
                if (!st.touch.report_pending and elapsed >= hold_ms) break;
            }
        }

        try self.injectTouchLocked(id, .up, x, y, 0);

        if (!self.paused) {
            var drain: usize = 0;
            while (st.touch.report_pending and drain < 6) : (drain += 1) {
                try self.stepMsUnlocked(self.tick_ms);
            }
        }
    }

    /// Perform a press + bounded hold/drain + release tap at `(x, y)`.
    pub fn touchTap(self: *WebSession, x: u16, y: u16, hold_ms: u32) !void {
        return self.touchTapId(0, x, y, hold_ms);
    }

    /// Load a binary (`P5`) or ASCII (`P2`) PGM image into the virtual `IMX708`
    /// optical sensor (or pass an empty slice to revert to the synthetic scene).
    pub fn loadCameraImage(self: *WebSession, bytes: []const u8) !void {
        if (bytes.len > max_cam_image_bytes) return error.SdFileTooLarge;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const st = try self.stateLocked();
        if (bytes.len == 0) {
            st.imx708.clearHostPgm();
            if (self.cam_image_bytes) |old| {
                self.allocator.free(old);
                self.cam_image_bytes = null;
            }
            return;
        }
        try st.imx708.loadHostPgm(bytes);
        const dup = try self.allocator.dupe(u8, bytes);
        if (self.cam_image_bytes) |old| self.allocator.free(old);
        self.cam_image_bytes = dup;
    }

    /// Forward any `parts/board_controls.zig` command (`button.press`, `button.set`,
    /// `power.button_ms`, `power.cycle`, `als.lux`, `accel.orientation`, `cover.set`,
    /// `battery.set`, `pd.contract`, `amp.jack`, `thermal.temp_mc`, `sd.present`,
    /// `faults.clear`, etc.).
    pub fn control(self: *WebSession, cmd: []const u8, arg: []const u8, out_buf: []u8) ![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const mounted = if (brd.custom_part) |*p| p else return error.NoBoardState;
        const res = try mounted.control(cmd, arg, out_buf);
        if (self.disk_sd != null) self.bindDiskSdToBoardLocked();
        return res;
    }

    pub fn refreshCount(self: *WebSession) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const st = self.stateLocked() catch return 0;
        return st.epd.refresh_count;
    }

    pub fn frontlightCool(self: *WebSession) u16 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const st = self.stateLocked() catch return 0;
        return st.epd.frontlight.cool_permille;
    }

    pub fn frontlightWarm(self: *WebSession) u16 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const st = self.stateLocked() catch return 0;
        return st.epd.frontlight.warm_permille;
    }

    /// Encode the visible `1072x1448` packed 4-bit EPD framebuffer as a deflate-compressed
    /// 4-bit grayscale PNG. When `after_gen` equals the current `epd.refresh_count`,
    /// returns `png = null` with zero encoding work (enabling HTTP `304 Not Modified`).
    /// Releases the session mutex before running zlib compression so simulation stays smooth.
    pub fn encodeFramePng(
        self: *WebSession,
        allocator: std.mem.Allocator,
        after_gen: ?u64,
    ) !FrameResult {
        var refresh: u64 = 0;
        var fl_cool: u16 = 0;
        var fl_warm: u16 = 0;
        var compression: web_png.Compression = .fast;
        var fb_copy: ?[]u8 = null;
        errdefer if (fb_copy) |buf| allocator.free(buf);

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const st = try self.stateLocked();
            refresh = st.epd.refresh_count;
            fl_cool = st.epd.frontlight.cool_permille;
            fl_warm = st.epd.frontlight.warm_permille;
            compression = self.png_compression;

            if (after_gen) |gen| {
                if (gen == refresh) {
                    return .{
                        .png = null,
                        .refresh_count = refresh,
                        .width = panel_width,
                        .height = panel_height,
                        .frontlight_cool = fl_cool,
                        .frontlight_warm = fl_warm,
                    };
                }
            }

            const copy = try allocator.alloc(u8, st.epd.visible.len);
            @memcpy(copy, st.epd.visible);
            fb_copy = copy;
        }

        const fb = fb_copy.?;
        defer allocator.free(fb);
        const png = try web_png.encodeGray4PngAllocWithCompression(
            allocator,
            panel_width,
            panel_height,
            fb,
            compression,
        );
        return .{
            .png = png,
            .refresh_count = refresh,
            .width = panel_width,
            .height = panel_height,
            .frontlight_cool = fl_cool,
            .frontlight_warm = fl_warm,
        };
    }

    /// Read interleaved stereo `i16` PCM samples (`L0, R0, L1, R1, ...`) produced
    /// since stereo frame sequence `seq`.
    pub fn readAudioSince(self: *WebSession, seq: u64, out_pcm: []i16) AudioChunk {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const rate_hz: u32 = if (self.stateLocked()) |st| st.dac.sampleRateHz() else |_| 48_000;
        return self.audio_tap.readSince(seq, out_pcm, rate_hz);
    }

    /// Lightweight state snapshot for `/api/events` SSE notifications.
    pub fn eventState(self: *WebSession) EventState {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const brd: ?*ra8.board.board.Board = if (self.opened) |*op| op.board() else null;
        return web_session_json.buildEventState(brd, self.audio_tap.total_frames, self.paused, self.boot_generation);
    }

    pub fn maxSdUploadBytes(self: *const WebSession) u64 {
        return if (self.disk_sd) |dc| dc.maxUploadBytes() else max_sd_file_bytes;
    }

    pub fn isSdDiskBacked(self: *const WebSession) bool {
        return self.disk_sd != null;
    }

    /// Stream a file into the virtual FAT32 microSD volume in 64 KiB chunks.
    /// Disk-backed sessions write directly to the sparse host image via `pwrite`
    /// with zero multi-GB RAM buffer; in-memory sessions stay capped at 32 MiB.
    pub fn uploadSdStream(
        self: *WebSession,
        rel_path: []const u8,
        content_len: u64,
        reader_ctx: *anyopaque,
        read_fn: StreamReadFn,
    ) !void {
        try validateSdRelPath(rel_path);
        if (content_len > self.maxSdUploadBytes()) return error.SdFileTooLarge;

        self.sd_upload_mutex.lockUncancelable(self.io);
        defer self.sd_upload_mutex.unlock(self.io);

        if (self.disk_sd) |dc| {
            const hooks: web_sd.LockHooks = .{
                .ctx = self,
                .lock = struct {
                    fn f(ctx: *anyopaque) void {
                        const s: *WebSession = @ptrCast(@alignCast(ctx));
                        s.mutex.lockUncancelable(s.io);
                    }
                }.f,
                .unlock = struct {
                    fn f(ctx: *anyopaque) void {
                        const s: *WebSession = @ptrCast(@alignCast(ctx));
                        s.mutex.unlock(s.io);
                    }
                }.f,
            };
            try web_sd.upsertFileStreaming(dc.store(), rel_path, content_len, reader_ctx, read_fn, hooks);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.pulseSdCardRemountLocked();
            return;
        }

        const n_bytes: usize = @intCast(content_len);
        const buf = try self.allocator.alloc(u8, n_bytes);
        defer self.allocator.free(buf);
        var filled: usize = 0;
        while (filled < n_bytes) {
            const take = @min(web_sd.stream_chunk_bytes, n_bytes - filled);
            const got = try read_fn(reader_ctx, buf[filled .. filled + take]);
            if (got == 0) return error.TruncatedBody;
            filled += got;
        }
        try self.uploadSdMem(rel_path, buf);
    }

    /// Upload a file into the virtual FAT32 microSD volume with strict path traversal
    /// rejection, preserving existing files already on the virtual SD card.
    pub fn uploadSdFile(self: *WebSession, rel_path: []const u8, bytes: []const u8) !void {
        try validateSdRelPath(rel_path);
        if (bytes.len > self.maxSdUploadBytes()) return error.SdFileTooLarge;

        if (self.disk_sd != null) {
            const SliceStream = struct {
                data: []const u8,
                off: usize = 0,
                fn read(ctx: *anyopaque, dst: []u8) StreamReadError!usize {
                    const s: *@This() = @ptrCast(@alignCast(ctx));
                    if (s.off >= s.data.len) return 0;
                    const n = @min(dst.len, s.data.len - s.off);
                    @memcpy(dst[0..n], s.data[s.off .. s.off + n]);
                    s.off += n;
                    return n;
                }
            };
            var ss: SliceStream = .{ .data = bytes };
            return self.uploadSdStream(rel_path, bytes.len, &ss, SliceStream.read);
        }
        return self.uploadSdMem(rel_path, bytes);
    }

    fn uploadSdMem(self: *WebSession, rel_path: []const u8, bytes: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;

        _ = st;
        try web_sd.upsertFileIntoImage(self.allocator, &brd.host_card.img, rel_path, bytes);
        self.pulseSdCardRemountLocked();
        self.syncSdToHostLocked();
    }

    /// Reads an existing file from the virtual FAT32 microSD volume.
    pub fn readSdFileAlloc(self: *WebSession, allocator: std.mem.Allocator, rel_path: []const u8, max_bytes: usize) ![]u8 {
        try validateSdRelPath(rel_path);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;
        if (!st.sd.card_present) return error.FileNotFound;
        const store: web_sd.SectorStore = if (self.disk_sd) |dc| dc.store() else .{ .mem_ro = &brd.host_card.img };
        return web_sd.readFileFromStore(allocator, store, rel_path, max_bytes);
    }

    /// Deletes a file from the virtual FAT32 microSD volume and pulses SDHI presence.
    pub fn deleteSdFile(self: *WebSession, rel_path: []const u8) !void {
        try validateSdRelPath(rel_path);
        self.sd_upload_mutex.lockUncancelable(self.io);
        defer self.sd_upload_mutex.unlock(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;
        if (!st.sd.card_present) return error.FileNotFound;
        const store: web_sd.SectorStore = if (self.disk_sd) |dc| dc.store() else .{ .mem_rw = &brd.host_card.img };
        try web_sd.deleteFileFromStore(store, rel_path);
        self.pulseSdCardRemountLocked();
        self.syncSdToHostLocked();
    }

    fn pulseSdCardRemountLocked(self: *WebSession) void {
        const op = &(self.opened orelse return);
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return;
        const prev_unsafe = st.sd.unsafe_hot_eject_latched;
        const prev_unsafe_cnt = st.sd.unsafe_hot_eject_count;
        if (self.disk_sd) |dc| {
            dc.resetBusState();
            st.sd.setCardPresent(false);
            st.sd.unsafe_hot_eject_latched = prev_unsafe;
            st.sd.unsafe_hot_eject_count = prev_unsafe_cnt;
            self.bindDiskSdToBoardLocked();
            st.syncInputsToGpio(&brd.pins);
            if (!self.paused and self.cpu0_started) {
                self.stepMsUnlocked(@min(self.tick_ms * 2, 20)) catch {};
            }
            st.sd.setCardPresent(true);
            self.bindDiskSdToBoardLocked();
            st.syncInputsToGpio(&brd.pins);
        } else {
            brd.host_card.state = .idle;
            brd.host_card.past_end = 0;
            st.sd.setCardPresent(false);
            st.sd.unsafe_hot_eject_latched = prev_unsafe;
            st.sd.unsafe_hot_eject_count = prev_unsafe_cnt;
            st.syncSdhiPresence();
            st.syncInputsToGpio(&brd.pins);
            if (!self.paused and self.cpu0_started) {
                self.stepMsUnlocked(@min(self.tick_ms * 2, 20)) catch {};
            }
            st.sd.setCardPresent(true);
            st.sd.setBackingInfo(self.sd_image_path orelse "", self.sd_writable, @as(u64, brd.host_card.capacity()) * 512);
            st.syncSdhiPresence();
            st.syncInputsToGpio(&brd.pins);
        }
    }

    /// Serialize the live virtual microSD file list as JSON to `writer`.
    pub fn listSdFilesJson(self: *WebSession, writer: *std.Io.Writer) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;
        const store: web_sd.SectorStore = if (self.disk_sd) |dc| dc.store() else .{ .mem_ro = &brd.host_card.img };
        try web_sd.writeStoreFilesJson(self.allocator, store, st.sd.card_present, st.sd.mounted_on_sdhi, st.sd.capacity_bytes, writer);
    }

    pub fn listSdFilesJsonAlloc(self: *WebSession, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try self.listSdFilesJson(&out.writer);
        return out.toOwnedSlice();
    }

    /// Serialize full session status, loaded ELFs, paused flag, EPD refresh count,
    /// audio sequence, all telemetry items (`collectTelemetry`, up to 64), active
    /// faults (`collectFaults`), and SD file summary as JSON.
    pub fn writeStatusJson(self: *WebSession, writer: *std.Io.Writer) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;
        const sinfo = ra8.session.custom_part.sessionInfo(brd);
        const store: web_sd.SectorStore = if (self.disk_sd) |dc| dc.store() else .{ .mem_ro = &brd.host_card.img };
        const sd_sum: web_sd.SdSummary = if (st.sd.card_present) web_sd.summarizeStore(self.allocator, store) else .{};

        try web_session_json.writeStatusJson(.{
            .part_name = sinfo.part_name,
            .paused = self.paused,
            .boot_generation = self.boot_generation,
            .sim_time_ns = st.now_ns,
            .refresh_count = st.epd.refresh_count,
            .frontlight_cool = st.epd.frontlight.cool_permille,
            .frontlight_warm = st.epd.frontlight.warm_permille,
            .frontlight_enabled = st.epd.frontlight.enabled(),
            .audio_seq = self.audio_tap.total_frames,
            .audio_snap = sinfo.audio orelse cp.AudioSnapshot{},
            .cpu0_loaded = self.cpu0_elf_bytes != null,
            .cpu0_name = self.cpu0Name(),
            .cpu0_size = if (self.cpu0_elf_bytes) |b| b.len else 0,
            .cpu0_is_fallback = self.cpu0_is_fallback,
            .cpu1_loaded = self.cpu1_loaded,
            .cpu1_name = self.cpu1Name(),
            .cpu1_size = if (self.cpu1_elf_bytes) |b| b.len else 0,
            .sd_present = st.sd.card_present,
            .sd_mounted = st.sd.mounted_on_sdhi,
            .sd_capacity_bytes = st.sd.capacity_bytes,
            .sd_summary = sd_sum,
            .max_sd_upload_bytes = self.maxSdUploadBytes(),
            .sd_disk_backed = self.isSdDiskBacked(),
            .telemetry = &sinfo.telemetry,
            .faults = &sinfo.faults,
        }, writer);
    }

    pub fn statusJsonAlloc(self: *WebSession, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try self.writeStatusJson(&out.writer);
        return out.toOwnedSlice();
    }

    fn cpu0Name(self: *const WebSession) []const u8 {
        return self.cpu0_name_buf[0..self.cpu0_name_len];
    }

    fn cpu1Name(self: *const WebSession) []const u8 {
        return self.cpu1_name_buf[0..self.cpu1_name_len];
    }

    fn setNameBuf(self: *WebSession, slot: ElfSlot, name: []const u8) void {
        const dst = switch (slot) {
            .cpu0 => &self.cpu0_name_buf,
            .cpu1 => &self.cpu1_name_buf,
        };
        const len_ptr = switch (slot) {
            .cpu0 => &self.cpu0_name_len,
            .cpu1 => &self.cpu1_name_len,
        };
        const n = @min(name.len, dst.len);
        @memcpy(dst[0..n], name[0..n]);
        len_ptr.* = n;
    }

    fn stateLocked(self: *WebSession) SessionError!*board.EreaderState {
        const op = &(self.opened orelse return error.NoSession);
        return board.EreaderState.fromBoard(op.board()) orelse error.NoBoardState;
    }

    fn closeLiveLocked(self: *WebSession) void {
        self.audio_tap.resetStream();
        if (self.cpu1_loaded) {
            self.cpu1.close(self.allocator);
            self.cpu1.* = .{};
            self.cpu1_loaded = false;
        }
        if (self.opened) |*op| {
            op.deinit();
            self.opened = null;
        }
        self.cpu0_started = false;
    }

    fn bindDiskSdToBoardLocked(self: *WebSession) void {
        const dc = self.disk_sd orelse return;
        const op = &(self.opened orelse return);
        const st = board.EreaderState.fromBoard(op.board()) orelse return;
        const ctrl = st.sdhi_ref orelse return;
        if (st.sd.card_present) {
            ctrl.card = dc.line();
            st.sd.setMountedOnSdhi(true);
            st.sd.setBackingInfo(self.sd_image_path orelse "", self.sd_writable, dc.capacityBytes());
        } else {
            ctrl.card = ra8.chip.periph.sdhi.line.absent;
            st.sd.setMountedOnSdhi(false);
        }
    }

    fn syncSdToHostLocked(self: *WebSession) void {
        if (self.disk_sd) |dc| {
            dc.sync();
            return;
        }
        if (!self.sd_writable) return;
        const path = self.sd_image_path orelse return;
        const op = &(self.opened orelse return);
        ra8.host.disk_file.replace(self.io, std.Io.Dir.cwd(), path, &op.board().host_card) catch {};
    }

    fn rebootLocked(self: *WebSession) !void {
        var sd_snap: web_sd.ImageSnapshot = .{};
        defer sd_snap.deinit(self.allocator);
        var disk_was_present: bool = true;

        if (self.opened) |*old_op| {
            const old_brd = old_op.board();
            if (board.EreaderState.fromBoard(old_brd)) |old_st| {
                if (self.disk_sd != null) {
                    disk_was_present = old_st.sd.card_present;
                } else {
                    sd_snap = try web_sd.ImageSnapshot.capture(self.allocator, &old_brd.host_card.img, old_st.sd.card_present);
                }
            }
        }

        self.closeLiveLocked();

        const elf0 = if (self.cpu0_elf_bytes) |raw0|
            try e2e_boot.ensureCortexMVectorTable(self.allocator, raw0, e2e_boot.cpu0_vector_vaddr, e2e_boot.cpu0_initial_sp)
        else
            try e2e_boot.buildThumbCounterElf(self.allocator, e2e_boot.cpu0_vector_vaddr, e2e_boot.cpu0_initial_sp);
        defer self.allocator.free(elf0.bytes);
        self.cpu0_is_fallback = !elf0.is_real_built_elf;

        self.opened = try ra8.session.openWithRegistry(self.allocator, self.io, .{ .elf_bytes = elf0.bytes, .history_frames = 0 }, self.registry, board.part_name);
        errdefer self.closeLiveLocked();

        const op = &self.opened.?;
        const sess = op.session();
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;

        sess.history = null;
        board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

        self.audio_tap.prev_tap = brd.audio.channels[1].listener;
        self.audio_tap.ssie_ch = &brd.audio.channels[1];
        self.audio_tap.dac = &st.dac;
        brd.audio.channels[1].listener = .{ .context = self.audio_tap, .sample = AudioTapRing.tapThunk };

        if (self.cpu1_elf_bytes) |raw1| {
            const elf1 = try e2e_boot.ensureCortexMVectorTable(self.allocator, raw1, e2e_boot.cpu1_vector_vaddr, e2e_boot.cpu1_initial_sp);
            defer self.allocator.free(elf1.bytes);
            try self.cpu1.openBytes(self.allocator, op, elf1.bytes);
            self.cpu1_loaded = true;
        }

        if (self.disk_sd) |dc| {
            self.initial_sd_loaded = true;
            dc.resetBusState();
            st.sd.setCardPresent(disk_was_present);
            self.bindDiskSdToBoardLocked();
            st.syncInputsToGpio(&brd.pins);
        } else if (sd_snap.valid) {
            sd_snap.restore(&brd.host_card.img);
            brd.host_card.state = .idle;
            brd.host_card.past_end = 0;
            st.sd.setCardPresent(sd_snap.present);
            st.sd.setBackingInfo("", self.sd_writable, if (sd_snap.present) @as(u64, brd.host_card.capacity()) * 512 else 0);
            st.syncSdhiPresence();
            st.syncInputsToGpio(&brd.pins);
        } else if (!self.initial_sd_loaded and self.sd_new_label_len > 0) {
            self.initial_sd_loaded = true;
            _ = brd.host_card.img.resize(128 * 1024);
            try web_sd.formatStoreFat32(.{ .mem_rw = &brd.host_card.img }, self.sd_new_label_buf[0..self.sd_new_label_len]);
            brd.host_card.state = .idle;
            st.sd.setCardPresent(true);
            st.sd.setBackingInfo("", self.sd_writable, @as(u64, brd.host_card.capacity()) * 512);
            st.syncSdhiPresence();
            st.syncInputsToGpio(&brd.pins);
        }
        if (self.cam_image_bytes) |pgm| {
            try st.imx708.loadHostPgm(pgm);
        }

        self.boot_generation +|= 1;
    }

    fn stepMsUnlocked(self: *WebSession, ms: u32) !void {
        const op = &(self.opened orelse return error.NoSession);
        const sess = op.session();

        var remaining_ms: u32 = @min(ms, 1000);
        while (remaining_ms > 0) {
            const slice_ms: u32 = @min(remaining_ms, 20);
            remaining_ms -= slice_ms;

            const cpu0_budget = @as(u64, slice_ms) * self.cpu0_insns_per_ms;
            try sess.setRunBudget(.cpu0, cpu0_budget);
            const cmd: ra8.session.api.Run = if (!self.cpu0_started) .run else .cont;
            _ = try sess.run(.cpu0, cmd);
            self.cpu0_started = true;

            if (self.cpu1_loaded and self.cpu1_insns_per_ms > 0) {
                const cpu1_budget = @as(u64, slice_ms) * self.cpu1_insns_per_ms;
                try sess.setRunBudget(.cpu1, cpu1_budget);
                _ = try sess.run(.cpu1, .cont);
            }
            self.total_steps +%= 1;
        }
    }

    fn injectTouchLocked(self: *WebSession, id: u8, action: TouchAction, x: u16, y: u16, pressure: u8) !void {
        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const mounted = if (brd.custom_part) |*p| p else return error.NoBoardState;
        if (!mounted.injectTouch(.{
            .id = id,
            .action = action.toCustomPart(),
            .x = x,
            .y = y,
            .pressure = pressure,
        })) {
            return error.TouchInjectFailed;
        }
    }
};

test "web_session validates ELF headers and strictly rejects SD path traversal" {
    const gpa = std.testing.allocator;

    try std.testing.expectError(error.InvalidElfMagic, validateElfBytes("not an elf"));
    var bad_body: [64]u8 = @splat(0);
    @memcpy(bad_body[0..4], "\x7fELF");
    try std.testing.expectError(error.InvalidElfImage, validateElfBytes(&bad_body));

    const valid = try e2e_boot.buildThumbCounterElf(gpa, e2e_boot.cpu0_vector_vaddr, e2e_boot.cpu0_initial_sp);
    defer gpa.free(valid.bytes);
    try validateElfBytes(valid.bytes);

    try validateSdRelPath("BOOKS/alice.epub");
    try validateSdRelPath("MUSIC/01_track.flac");
    try validateSdRelPath("DICTS/EN.RDIC");
    try validateSdRelPath("readme.txt");

    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath(""));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("/etc/passwd"));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("../secret.bin"));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("BOOKS/../secret.bin"));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("BOOKS/./book.epub"));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("BOOKS\\alice.epub"));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("BOOKS/bad\x00name.epub"));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("BOOKS//alice.epub"));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("BOOKS/"));
    try std.testing.expectError(error.InvalidSdPath, validateSdRelPath("C:book.epub"));
}

test "web_session AudioTapRing streams stereo i16 PCM with sequence tracking and overflow clamp" {
    var ring = AudioTapRing{};
    ring.pushStereoFrame(1000, -1000);
    ring.pushStereoFrame(2000, -2000);
    ring.pushStereoFrame(3000, -3000);

    var pcm: [4]i16 = undefined;
    const c1 = ring.readSince(0, &pcm, 48_000);
    try std.testing.expectEqual(@as(usize, 4), c1.samples_copied);
    try std.testing.expectEqual(@as(u64, 2), c1.seq);
    try std.testing.expectEqual(@as(u32, 48_000), c1.sample_rate_hz);
    try std.testing.expectEqualSlices(i16, &.{ 1000, -1000, 2000, -2000 }, &pcm);

    const c2 = ring.readSince(c1.seq, &pcm, 48_000);
    try std.testing.expectEqual(@as(usize, 2), c2.samples_copied);
    try std.testing.expectEqual(@as(u64, 3), c2.seq);
    try std.testing.expectEqualSlices(i16, &.{ 3000, -3000 }, pcm[0..2]);

    const c3 = ring.readSince(c2.seq, &pcm, 48_000);
    try std.testing.expectEqual(@as(usize, 0), c3.samples_copied);
    try std.testing.expectEqual(@as(u64, 3), c3.seq);
}

test "web_session live lifecycle: ELF hot-swap, controls, touch, 304 PNG, audio tap, SD FAT32, and JSON status" {
    const gpa = std.testing.allocator;
    const ws = try WebSession.init(gpa, .{
        .io = std.testing.io,
        .cpu0_insns_per_ms = 200,
        .cpu1_insns_per_ms = 100,
    });
    defer ws.deinit();

    try std.testing.expect(!ws.isPaused());
    try std.testing.expect(try ws.tick());
    ws.setPaused(true);
    try std.testing.expect(ws.isPaused());
    try std.testing.expect(!(try ws.stepMs(10)));
    ws.setPaused(false);
    try std.testing.expect(try ws.stepMs(5));

    var ctl_buf: [128]u8 = undefined;
    {
        ws.mutex.lockUncancelable(ws.io);
        defer ws.mutex.unlock(ws.io);
        const brd = ws.opened.?.board();
        board.driveGpioOutput(&brd.pins, pins.periph_5v_en, true);
        board.driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
        board.driveGpioOutput(&brd.pins, pins.epd_pwrup, true);
        board.driveGpioOutput(&brd.pins, pins.epd_vcom_ctrl, true);
        board.driveGpioOutput(&brd.pins, pins.tp_pwr_en, true);
        board.driveGpioOutput(&brd.pins, pins.tp_xres_n, true);
    }

    _ = try ws.control("epd.fill", "7", &ctl_buf);
    try std.testing.expectEqualStrings("ok=true,refreshes=1", try ws.control("epd.refresh", "gc16", &ctl_buf));
    _ = try ws.control("frontlight.set", "600,400,25000", &ctl_buf);
    _ = try ws.control("als.lux", "250", &ctl_buf);
    _ = try ws.control("cover.set", "closed", &ctl_buf);
    _ = try ws.control("cover.set", "open", &ctl_buf);
    _ = try ws.control("pd.contract", "20000,3000", &ctl_buf);

    try std.testing.expectEqual(@as(u64, 1), ws.refreshCount());
    try std.testing.expectEqual(@as(u16, 600), ws.frontlightCool());
    try std.testing.expectEqual(@as(u16, 400), ws.frontlightWarm());

    const f1 = try ws.encodeFramePng(gpa, null);
    defer if (f1.png) |p| gpa.free(p);
    try std.testing.expect(f1.png != null);
    try std.testing.expectEqualSlices(u8, &web_png.png_signature, f1.png.?[0..8]);
    try std.testing.expectEqual(@as(u64, 1), f1.refresh_count);

    const f_same = try ws.encodeFramePng(gpa, f1.refresh_count);
    try std.testing.expectEqual(@as(?[]u8, null), f_same.png);

    try ws.touchDown(536, 724);
    try ws.touchMove(540, 720);
    try ws.touchUp(540, 720);
    try ws.touchTap(100, 200, 10);
    try std.testing.expectError(error.InvalidTouchCoords, ws.touchDown(panel_width, 0));
    try std.testing.expectError(error.InvalidTouchCoords, ws.touchDown(0, panel_height));

    {
        ws.mutex.lockUncancelable(ws.io);
        defer ws.mutex.unlock(ws.io);
        const brd = ws.opened.?.board();
        const st = board.EreaderState.fromBoard(brd).?;
        st.dac.setPowerRails(true, true);
        const ch1 = ssie.channelAddress(1);
        brd.audio.write(ch1 + ssie.off_ssicr, 4, ssie.field.ten | (1 << ssie.tap.dwl_shift) | ssie.tap.pdta);
        brd.audio.write(ch1 + ssie.off_ssiftdr, 4, 12345);
        brd.audio.write(ch1 + ssie.off_ssiftdr, 4, @as(u16, @bitCast(@as(i16, -12345))));
        try std.testing.expectEqual(@as(u64, 1), st.dac.frames_rx);
    }
    var pcm_out: [8]i16 = undefined;
    const chunk = ws.readAudioSince(0, &pcm_out);
    try std.testing.expectEqual(@as(usize, 2), chunk.samples_copied);
    try std.testing.expectEqual(@as(u64, 1), chunk.seq);
    try std.testing.expectEqualSlices(i16, &.{ 12345, -12345 }, pcm_out[0..2]);

    try std.testing.expectError(error.InvalidSdPath, ws.uploadSdFile("../escape.txt", "bad"));
    try ws.uploadSdFile("BOOKS/hello.epub", "PK\x03\x04hello");
    try ws.uploadSdFile("MUSIC/clip.wav", "RIFFdemo");

    const sd_json = try ws.listSdFilesJsonAlloc(gpa);
    defer gpa.free(sd_json);
    const sd_parsed = try std.json.parseFromSlice(std.json.Value, gpa, sd_json, .{});
    defer sd_parsed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, sd_json, "BOOKS/hello.epub") != null);
    try std.testing.expect(std.mem.indexOf(u8, sd_json, "MUSIC/clip.wav") != null);

    const elf0 = try e2e_boot.buildThumbCounterElf(gpa, e2e_boot.cpu0_vector_vaddr, e2e_boot.cpu0_initial_sp);
    defer gpa.free(elf0.bytes);
    const elf1 = try e2e_boot.buildThumbCounterElf(gpa, e2e_boot.cpu1_vector_vaddr, e2e_boot.cpu1_initial_sp);
    defer gpa.free(elf1.bytes);
    try ws.loadElf(.cpu0, "app_cpu0.elf", elf0.bytes, false);
    try ws.loadElf(.cpu1, "app_cpu1.elf", elf1.bytes, true);
    try std.testing.expect(try ws.stepMs(5));

    const sd_after = try ws.listSdFilesJsonAlloc(gpa);
    defer gpa.free(sd_after);
    try std.testing.expect(std.mem.indexOf(u8, sd_after, "BOOKS/hello.epub") != null);

    const status_json = try ws.statusJsonAlloc(gpa);
    defer gpa.free(status_json);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, status_json, .{});
    defer parsed.deinit();
    const root_obj = parsed.value.object;
    try std.testing.expectEqualStrings("ereader", root_obj.get("board").?.string);
    try std.testing.expect(root_obj.get("telemetry").?.array.items.len > 20);
    try std.testing.expectEqual(@as(i64, 0), root_obj.get("telemetry_dropped").?.integer);
    const elfs_obj = root_obj.get("elfs").?.object;
    try std.testing.expectEqualStrings("app_cpu0.elf", elfs_obj.get("cpu0").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("app_cpu1.elf", elfs_obj.get("cpu1").?.object.get("name").?.string);
    const sd_obj = root_obj.get("sd").?.object;
    try std.testing.expectEqual(@as(i64, 2), sd_obj.get("file_count").?.integer);
}

test "web_session handles concurrent pump thread and HTTP-style readers safely" {
    const gpa = std.testing.allocator;
    const ws = try WebSession.init(gpa, .{
        .io = std.testing.io,
        .cpu0_insns_per_ms = 500,
        .tick_ms = 5,
    });
    defer ws.deinit();

    // Before TP_PWR_EN / TP_XRES_N are raised, touch injection honestly reports TouchInjectFailed.
    try std.testing.expectError(error.TouchInjectFailed, ws.touchDown(200, 300));
    {
        ws.mutex.lockUncancelable(ws.io);
        defer ws.mutex.unlock(ws.io);
        const brd = ws.opened.?.board();
        board.driveGpioOutput(&brd.pins, pins.tp_pwr_en, true);
        board.driveGpioOutput(&brd.pins, pins.tp_xres_n, true);
    }

    var stop_flag = std.atomic.Value(bool).init(false);
    const PumpCtx = struct {
        ws: *WebSession,
        stop: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            var iters: usize = 0;
            while (!ctx.stop.load(.acquire) and iters < 30) : (iters += 1) {
                _ = ctx.ws.tick() catch break;
            }
        }
    };

    const t = try std.Thread.spawn(.{}, PumpCtx.run, .{PumpCtx{ .ws = ws, .stop = &stop_flag }});
    defer {
        stop_flag.store(true, .release);
        t.join();
    }

    var ctl_buf: [64]u8 = undefined;
    var pcm: [16]i16 = undefined;
    for (0..8) |i| {
        const ev = ws.eventState();
        try std.testing.expectEqual(@as(u32, 1), ev.boot_generation);
        _ = try ws.control("als.lux", if ((i & 1) == 0) "100" else "500", &ctl_buf);
        try ws.touchDown(200, 300);
        try ws.touchUp(200, 300);
        _ = ws.readAudioSince(0, &pcm);
        const fr = try ws.encodeFramePng(gpa, if (i > 0) ev.refresh_count else null);
        if (fr.png) |p| gpa.free(p);
        const st = try ws.statusJsonAlloc(gpa);
        gpa.free(st);
    }
    stop_flag.store(true, .release);
}

test "web_session boots real freestanding cpu0 + cpu1 ELFs and encodes compressed live Launcher PNG" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const raw0 = readBoundedFileAlloc(gpa, io, e2e_boot.cpu0_elf_path, max_elf_bytes) catch return;
    defer gpa.free(raw0);
    const raw1 = readBoundedFileAlloc(gpa, io, e2e_boot.cpu1_elf_path, max_elf_bytes) catch return;
    defer gpa.free(raw1);

    const ws = try WebSession.init(gpa, .{
        .io = io,
        .cpu0_elf = raw0,
        .cpu0_name = "ra8_dap_ereader_cpu0_m85.elf",
        .cpu1_elf = raw1,
        .cpu1_name = "ra8_dap_ereader_cpu1_m33.elf",
        .cpu0_insns_per_ms = 250_000,
        .cpu1_insns_per_ms = 20_000,
        .tick_ms = 10,
    });
    defer ws.deinit();

    var rounds: usize = 0;
    while (rounds < 60 and ws.refreshCount() == 0) : (rounds += 1) {
        _ = try ws.tick();
    }
    try std.testing.expect(ws.refreshCount() >= 1);

    const fr = try ws.encodeFramePng(gpa, null);
    defer if (fr.png) |p| gpa.free(p);
    try std.testing.expect(fr.png != null);
    try std.testing.expectEqualSlices(u8, &web_png.png_signature, fr.png.?[0..8]);
    // Deflate-compressed 1072x1448 4-bit grayscale Launcher PNG should stay compact for cellular.
    try std.testing.expect(fr.png.?.len < 96 * 1024);

    const unchanged = try ws.encodeFramePng(gpa, fr.refresh_count);
    try std.testing.expectEqual(@as(?[]u8, null), unchanged.png);

    const status = try ws.statusJsonAlloc(gpa);
    defer gpa.free(status);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, status, .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.object.get("has_critical_fault").?.bool);
}

test "web_session init failure and loadElf reboot rollback preserve prior ELF with zero double-free" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. WebSession.init error after deinitInner errdefer must not double-free reg/cpu1/tap.
    try std.testing.expectError(
        error.InvalidElfMagic,
        WebSession.init(gpa, .{ .io = io, .cpu0_elf = "not-an-elf" }),
    );

    const good0 = try e2e_boot.buildThumbCounterElf(gpa, e2e_boot.cpu0_vector_vaddr, e2e_boot.cpu0_initial_sp);
    defer gpa.free(good0.bytes);

    // Build a syntactically valid ELF32 header with zero PT_LOAD segments so
    // validateElfBytes passes while rebootLocked fails with error.NoLoadableSegment.
    var no_seg_elf: [52]u8 = @splat(0);
    @memcpy(no_seg_elf[0..4], "\x7fELF");
    no_seg_elf[4] = 1; // ELFCLASS32
    no_seg_elf[5] = 1; // ELFDATA2LSB
    no_seg_elf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, no_seg_elf[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, no_seg_elf[18..20], 40, .little); // EM_ARM
    std.mem.writeInt(u32, no_seg_elf[20..24], 1, .little); // EV_CURRENT
    std.mem.writeInt(u16, no_seg_elf[40..42], 52, .little); // e_ehsize
    std.mem.writeInt(u16, no_seg_elf[42..44], 32, .little); // e_phentsize
    try validateElfBytes(&no_seg_elf);

    // 2. WebSession.init failure in cpu1 validation after cpu0 + sd_image_path were allocated.
    try std.testing.expectError(
        error.InvalidElfMagic,
        WebSession.init(gpa, .{
            .io = io,
            .sd_image_path = "nonexistent-sd.img",
            .cpu0_elf = good0.bytes,
            .cpu1_elf = "bad-cpu1",
        }),
    );

    // 3. WebSession.init failure in rebootLocked() with valid-header zero-segment ELF.
    try std.testing.expectError(
        error.NoLoadableSegment,
        WebSession.init(gpa, .{ .io = io, .cpu0_elf = &no_seg_elf }),
    );

    // 4. loadElf rollback on rebootLocked() failure preserves prior ELF bytes & name cleanly.
    const ws = try WebSession.init(gpa, .{
        .io = io,
        .cpu0_elf = good0.bytes,
        .cpu0_name = "good_cpu0.elf",
        .cpu0_insns_per_ms = 500,
        .tick_ms = 5,
    });
    defer ws.deinit();

    try std.testing.expectError(
        error.NoLoadableSegment,
        ws.loadElf(.cpu0, "broken_cpu0.elf", &no_seg_elf, true),
    );
    try std.testing.expectError(
        error.NoLoadableSegment,
        ws.loadElf(.cpu1, "broken_cpu1.elf", &no_seg_elf, true),
    );

    const status = try ws.statusJsonAlloc(gpa);
    defer gpa.free(status);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, status, .{});
    defer parsed.deinit();
    const elfs_obj = parsed.value.object.get("elfs").?.object;
    try std.testing.expectEqualStrings("good_cpu0.elf", elfs_obj.get("cpu0").?.object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(good0.bytes.len)), elfs_obj.get("cpu0").?.object.get("size").?.integer);
    try std.testing.expectEqual(@as(i64, 0), elfs_obj.get("cpu1").?.object.get("size").?.integer);

    // Session remains healthy for subsequent reboots and ELF swaps with zero double-free.
    try ws.reboot();
    try ws.loadElf(.cpu0, "good_cpu0_v2.elf", good0.bytes, true);
}

test "web_session supports disk-backed sparse FAT32 SD image with streaming > 32 MiB upload and status metadata" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const img_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(img_dir);
    const img_path = try std.fmt.allocPrint(gpa, "{s}/session128.img", .{img_dir});
    defer gpa.free(img_path);

    const cap_bytes: u64 = 128 * 1024 * 1024;
    {
        var f = try std.Io.Dir.cwd().createFile(io, img_path, .{ .read = true, .truncate = true });
        defer f.close(io);
        try f.setLength(io, cap_bytes);
    }

    const ws = try WebSession.init(gpa, .{
        .io = io,
        .sd_image_path = img_path,
        .sd_writable = true,
        .cpu0_insns_per_ms = 500,
        .tick_ms = 5,
    });
    defer ws.deinit();

    try std.testing.expect(ws.isSdDiskBacked());
    try std.testing.expectEqual(cap_bytes, ws.maxSdUploadBytes());

    const StreamGen = struct {
        pos: u64 = 0,
        total: u64,
        fn read(ctx: *anyopaque, dst: []u8) StreamReadError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.pos >= self.total) return 0;
            const n: usize = @intCast(@min(@as(u64, dst.len), self.total - self.pos));
            @memset(dst[0..n], 0x5A);
            self.pos += n;
            return n;
        }
    };
    const big_len: u64 = 34 * 1024 * 1024;
    var gen = StreamGen{ .total = big_len };
    try ws.uploadSdStream("BOOKS/big_manga.epub", big_len, &gen, StreamGen.read);

    // Toggle sd.present off/on and reboot: DiskCard remains attached and files persist on disk!
    var ctl_buf: [64]u8 = undefined;
    _ = try ws.control("sd.present", "0", &ctl_buf);
    _ = try ws.control("sd.present", "1", &ctl_buf);
    try ws.reboot();

    const status = try ws.statusJsonAlloc(gpa);
    defer gpa.free(status);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, status, .{});
    defer parsed.deinit();
    const sd_obj = parsed.value.object.get("sd").?.object;
    try std.testing.expect(sd_obj.get("disk_backed").?.bool);
    try std.testing.expectEqual(@as(i64, @intCast(cap_bytes)), sd_obj.get("max_upload_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, @intCast(cap_bytes)), sd_obj.get("capacity_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 1), sd_obj.get("file_count").?.integer);
    try std.testing.expectEqual(@as(i64, @intCast(big_len)), sd_obj.get("total_bytes").?.integer);

    const list = try ws.listSdFilesJsonAlloc(gpa);
    defer gpa.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, "BOOKS/big_manga.epub") != null);
}

test "web_session supports multi-touch contact IDs, camera PGM upload across reboot, and fault-free SD remount" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const ws = try WebSession.init(gpa, .{
        .io = io,
        .sd_new_spec = "fat32:MYBOOKS",
        .cpu0_insns_per_ms = 200,
        .tick_ms = 5,
    });
    defer ws.deinit();

    {
        ws.mutex.lockUncancelable(io);
        defer ws.mutex.unlock(io);
        const brd = ws.opened.?.board();
        board.driveGpioOutput(&brd.pins, pins.tp_pwr_en, true);
        board.driveGpioOutput(&brd.pins, pins.tp_xres_n, true);
        board.driveGpioOutput(&brd.pins, pins.sd_pwr_en, true);
        board.driveGpioOutput(&brd.pins, pins.sd_io_req, true);
    }

    // 1. Multi-touch simultaneous contacts (id=0 and id=1) for pinch gestures.
    try ws.injectTouchId(0, .down, 300, 500, 200);
    try ws.injectTouchId(1, .down, 700, 900, 200);
    {
        ws.mutex.lockUncancelable(io);
        defer ws.mutex.unlock(io);
        const st = board.EreaderState.fromBoard(ws.opened.?.board()).?;
        try std.testing.expectEqual(@as(usize, 2), st.touch.activeCount());
    }
    try ws.injectTouchId(0, .up, 300, 500, 0);
    try ws.injectTouchId(1, .cancel, 700, 900, 0);
    try std.testing.expectError(error.InvalidTouchCoords, ws.injectTouchId(10, .down, 100, 100, 200));

    // 2. Camera PGM image upload, persistence across reboot, invalid PGM rejection, and clear.
    const pgm = "P5\n2 2\n255\n\x10\x40\x80\xF0";
    try ws.loadCameraImage(pgm);
    try ws.reboot();
    {
        ws.mutex.lockUncancelable(io);
        defer ws.mutex.unlock(io);
        const st = board.EreaderState.fromBoard(ws.opened.?.board()).?;
        try std.testing.expect(st.imx708.hasHostPgm());
    }
    try std.testing.expectError(error.InvalidPgm, ws.loadCameraImage("NOT_A_PGM"));
    try ws.loadCameraImage("");
    {
        ws.mutex.lockUncancelable(io);
        defer ws.mutex.unlock(io);
        const st = board.EreaderState.fromBoard(ws.opened.?.board()).?;
        try std.testing.expect(!st.imx708.hasHostPgm());
    }

    // 3. Uploading an SD file while SD_PWR_EN is active does NOT falsely latch SD_UNSAFE_HOT_EJECT.
    try ws.uploadSdFile("BOOKS/novel.epub", "hello-epub");
    {
        ws.mutex.lockUncancelable(io);
        defer ws.mutex.unlock(io);
        const st = board.EreaderState.fromBoard(ws.opened.?.board()).?;
        try std.testing.expect(!st.sd.unsafe_hot_eject_latched);
        try std.testing.expect(st.sd.card_present);
    }
}
