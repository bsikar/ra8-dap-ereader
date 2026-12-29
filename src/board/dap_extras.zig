//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding DAP Extras feature modules for `bsikar/ra8-dap-ereader`:
//! - Deterministic seeded Fisher-Yates `ShuffleQueue` & `RepeatMode` (`off`, `all`,
//!   `one`, `ab_loop`) with `AbLoopState` millisecond A/B loop markers
//! - Persistent standard Extended M3U `FavoritesStore` (`/STATE/FAVS.M3U`)
//! - `SleepTimer` (`off`, 15/30/45/60/90 min, `end_of_track`) with 30 s fade-out
//! - `PocketHoldLock` state machine (touch/button guard, optional volume pass,
//!   clean Power double-tap / long-press / switch unlock)
//! - Real `WavClipWriter` for `/RECORDINGS/REC_0001.WAV` (valid 44-byte RIFF/WAVE
//!   16-bit or 24-bit mono/stereo PCM, sequential 8.3 clip naming, overflow-safe
//!   streaming append, and header finalization patch).

const std = @import("std");
const wav_parser = @import("wav_parser.zig");

// ============================================================================
// 1. Repeat Modes, A/B Loop, and Deterministic Seeded Shuffle Queue
// ============================================================================

pub const max_shuffle_tracks: usize = 256;

pub const RepeatMode = enum(u8) {
    off = 0,
    all = 1,
    one = 2,
    ab_loop = 3,

    pub fn label(self: RepeatMode) []const u8 {
        return switch (self) {
            .off => "Off",
            .all => "All",
            .one => "One",
            .ab_loop => "A-B",
        };
    }

    pub fn next(self: RepeatMode) RepeatMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const AbLoopError = error{
    MissingMarkA,
    InvalidRange,
};

pub const AbLoopState = struct {
    mark_a_ms: ?u32 = null,
    mark_b_ms: ?u32 = null,
    active: bool = false,

    pub fn setA(self: *AbLoopState, pos_ms: u32) void {
        self.mark_a_ms = pos_ms;
        self.mark_b_ms = null;
        self.active = false;
    }

    pub fn setB(self: *AbLoopState, pos_ms: u32) AbLoopError!void {
        const a = self.mark_a_ms orelse return error.MissingMarkA;
        if (pos_ms <= a) return error.InvalidRange;
        self.mark_b_ms = pos_ms;
        self.active = true;
    }

    pub fn clear(self: *AbLoopState) void {
        self.mark_a_ms = null;
        self.mark_b_ms = null;
        self.active = false;
    }

    /// 3-step hardware button helper: set A -> set B & activate -> clear.
    pub fn toggleStep(self: *AbLoopState, pos_ms: u32) AbLoopError!void {
        if (self.mark_a_ms == null) {
            self.setA(pos_ms);
        } else if (!self.active) {
            try self.setB(pos_ms);
        } else {
            self.clear();
        }
    }

    /// Returns `mark_a_ms` when loop is active and playback reached `mark_b_ms`.
    pub fn shouldSeekToA(self: *const AbLoopState, pos_ms: u32) ?u32 {
        if (!self.active) return null;
        const a = self.mark_a_ms orelse return null;
        const b = self.mark_b_ms orelse return null;
        if (pos_ms >= b) return a;
        return null;
    }
};

fn xorshift32(state: *u32) u32 {
    var x = state.*;
    if (x == 0) x = 0x9E37_79B9;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state.* = x;
    return x;
}

pub const ShuffleQueue = struct {
    order: [max_shuffle_tracks]u16 = @splat(0),
    count: u16 = 0,
    cursor: u16 = 0,
    enabled: bool = false,
    seed: u32 = 0x9E37_79B9,

    pub fn init(track_count: u16, seed: u32, enabled: bool) ShuffleQueue {
        var self = ShuffleQueue{
            .count = @min(track_count, @as(u16, max_shuffle_tracks)),
            .cursor = 0,
            .enabled = enabled,
            .seed = if (seed == 0) 0x9E37_79B9 else seed,
        };
        for (0..self.count) |i| {
            self.order[i] = @intCast(i);
        }
        if (enabled and self.count > 1) {
            self.shuffleRange(0, self.count);
        }
        return self;
    }

    fn shuffleRange(self: *ShuffleQueue, start: u16, end: u16) void {
        if (end <= start + 1) return;
        var rng = self.seed;
        var i: usize = end - 1;
        while (i > start) : (i -= 1) {
            const span: u32 = @intCast(i - start + 1);
            const j: usize = start + @as(usize, xorshift32(&rng) % span);
            const tmp = self.order[i];
            self.order[i] = self.order[j];
            self.order[j] = tmp;
        }
        self.seed = rng;
    }

    /// Toggles shuffle while keeping `current_track` pinned at the active slot.
    pub fn setEnabled(self: *ShuffleQueue, enabled: bool, current_track: u16, seed: u32) void {
        self.enabled = enabled;
        if (seed != 0) self.seed = seed;
        for (0..self.count) |i| {
            self.order[i] = @intCast(i);
        }
        if (self.count == 0) {
            self.cursor = 0;
            return;
        }
        const pinned = @min(current_track, self.count - 1);
        if (!enabled) {
            self.cursor = pinned;
            return;
        }
        // Place pinned track at index 0 and shuffle remaining 1..count-1.
        self.order[0] = pinned;
        self.order[pinned] = 0;
        self.cursor = 0;
        if (self.count > 2) {
            self.shuffleRange(1, self.count);
        }
    }

    pub fn orderSlice(self: *const ShuffleQueue) []const u16 {
        return self.order[0..self.count];
    }

    pub fn currentTrack(self: *const ShuffleQueue) ?u16 {
        if (self.count == 0 or self.cursor >= self.count) return null;
        return self.order[self.cursor];
    }

    pub fn peekNext(self: *const ShuffleQueue, repeat: RepeatMode) ?u16 {
        if (self.count == 0) return null;
        if (repeat == .one or repeat == .ab_loop) return self.order[self.cursor];
        if (self.cursor + 1 < self.count) return self.order[self.cursor + 1];
        if (repeat == .all) return self.order[0];
        return null;
    }

    pub fn advance(self: *ShuffleQueue, repeat: RepeatMode) ?u16 {
        if (self.count == 0) return null;
        if (repeat == .one or repeat == .ab_loop) return self.order[self.cursor];
        if (self.cursor + 1 < self.count) {
            self.cursor += 1;
            return self.order[self.cursor];
        }
        if (repeat == .all) {
            self.cursor = 0;
            return self.order[0];
        }
        return null;
    }

    pub fn previous(self: *ShuffleQueue, repeat: RepeatMode) ?u16 {
        if (self.count == 0) return null;
        if (repeat == .one or repeat == .ab_loop) return self.order[self.cursor];
        if (self.cursor > 0) {
            self.cursor -= 1;
            return self.order[self.cursor];
        }
        if (repeat == .all) {
            self.cursor = self.count - 1;
            return self.order[self.cursor];
        }
        return null;
    }
};

// ============================================================================
// 2. Persistent Favorites Playlist Store (`/STATE/FAVS.M3U`, Extended M3U)
// ============================================================================

pub const favs_file_path = "/STATE/FAVS.M3U";
pub const favs_file_name = "FAVS.M3U";
pub const favs_m3u_header = "#EXTM3U\n";
pub const max_favorites: usize = 64;
pub const max_fav_path_len: usize = 64;
pub const max_favs_serialized_bytes: usize = favs_m3u_header.len + max_favorites * (max_fav_path_len + 1);

pub const FavError = error{
    StoreFull,
    InvalidPath,
    BufferTooSmall,
    InvalidFormat,
    TooManyEntries,
    DuplicateEntry,
};

pub const FavoriteEntry = struct {
    path_buf: [max_fav_path_len]u8 = @splat(0),
    path_len: u8 = 0,

    pub fn path(self: *const FavoriteEntry) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

fn isValidFavPath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_fav_path_len) return false;
    if (path[0] == '#') return false;
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    for (path) |c| {
        if (c < 0x20 or c == 0x7F) return false;
    }
    return true;
}

pub const FavoritesStore = struct {
    entries: [max_favorites]FavoriteEntry = @splat(.{}),
    len: u16 = 0,
    dirty: bool = false,

    pub fn count(self: *const FavoritesStore) usize {
        return self.len;
    }

    pub fn entryAt(self: *const FavoritesStore, idx: usize) ?[]const u8 {
        if (idx >= self.len) return null;
        return self.entries[idx].path();
    }

    pub fn contains(self: *const FavoritesStore, path: []const u8) bool {
        if (path.len == 0) return false;
        for (self.entries[0..self.len]) |*entry| {
            if (std.ascii.eqlIgnoreCase(entry.path(), path)) return true;
        }
        return false;
    }

    /// Adds `path` if absent (case-insensitive deduplication). Returns `true` if inserted.
    pub fn add(self: *FavoritesStore, path: []const u8) FavError!bool {
        if (!isValidFavPath(path)) return error.InvalidPath;
        if (self.contains(path)) return false;
        if (self.len >= max_favorites) return error.StoreFull;
        var ent = FavoriteEntry{ .path_len = @intCast(path.len) };
        @memcpy(ent.path_buf[0..path.len], path);
        self.entries[self.len] = ent;
        self.len += 1;
        self.dirty = true;
        return true;
    }

    /// Removes `path` (case-insensitive) preserving relative order. Returns `true` if removed.
    pub fn remove(self: *FavoritesStore, path: []const u8) bool {
        if (path.len == 0) return false;
        for (0..self.len) |i| {
            if (std.ascii.eqlIgnoreCase(self.entries[i].path(), path)) {
                var j = i;
                while (j + 1 < self.len) : (j += 1) {
                    self.entries[j] = self.entries[j + 1];
                }
                self.len -= 1;
                self.entries[self.len] = .{};
                self.dirty = true;
                return true;
            }
        }
        return false;
    }

    /// Toggles membership. Returns `true` if now favorited, `false` if removed.
    pub fn toggle(self: *FavoritesStore, path: []const u8) FavError!bool {
        if (!isValidFavPath(path)) return error.InvalidPath;
        if (self.remove(path)) return false;
        _ = try self.add(path);
        return true;
    }

    pub fn clear(self: *FavoritesStore) void {
        self.entries = @splat(.{});
        self.len = 0;
        self.dirty = true;
    }

    pub fn serializedSize(self: *const FavoritesStore) usize {
        var total: usize = favs_m3u_header.len;
        for (self.entries[0..self.len]) |*e| {
            total += @as(usize, e.path_len) + 1;
        }
        return total;
    }

    /// Serializes favorites as portable Extended M3U (`#EXTM3U` + one track path per line).
    pub fn encode(self: *const FavoritesStore, out: []u8) FavError![]const u8 {
        const needed = self.serializedSize();
        if (out.len < needed) return error.BufferTooSmall;
        var pos: usize = 0;
        @memcpy(out[pos .. pos + favs_m3u_header.len], favs_m3u_header);
        pos += favs_m3u_header.len;
        for (self.entries[0..self.len]) |*e| {
            const p = e.path();
            @memcpy(out[pos .. pos + p.len], p);
            pos += p.len;
            out[pos] = '\n';
            pos += 1;
        }
        return out[0..pos];
    }

    /// Single-sourced in-place Extended M3U decoder writing directly into `out`
    /// (zero multi-KiB stack copy on CPU0 DTCM). Leaves `out` unmodified on error.
    pub noinline fn decodeInto(data: []const u8, out: *FavoritesStore) FavError!void {
        // Pass 1: validate header, line syntax, bounds, and case-insensitive uniqueness.
        var saw_header = false;
        var seen_slices: [max_favorites][]const u8 = undefined;
        var seen_count: usize = 0;

        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            if (!saw_header) {
                if (!std.mem.eql(u8, line, "#EXTM3U")) return error.InvalidFormat;
                saw_header = true;
                continue;
            }
            if (line[0] == '#') continue;
            if (!isValidFavPath(line)) return error.InvalidPath;
            if (seen_count >= max_favorites) return error.TooManyEntries;
            for (seen_slices[0..seen_count]) |prev| {
                if (std.ascii.eqlIgnoreCase(prev, line)) return error.DuplicateEntry;
            }
            seen_slices[seen_count] = line;
            seen_count += 1;
        }
        if (!saw_header) return error.InvalidFormat;

        // Pass 2: commit atomically into `out`.
        out.clear();
        for (seen_slices[0..seen_count], 0..) |p, i| {
            out.entries[i].path_len = @intCast(p.len);
            @memcpy(out.entries[i].path_buf[0..p.len], p);
        }
        out.len = @intCast(seen_count);
        out.dirty = false;
    }

    pub fn decode(data: []const u8) FavError!FavoritesStore {
        var store = FavoritesStore{};
        try decodeInto(data, &store);
        return store;
    }
};

// ============================================================================
// 3. Sleep Timer (`off / 15 / 30 / 45 / 60 / 90 min / end_of_track`, 30s fade)
// ============================================================================

pub const default_sleep_fade_ms: u32 = 30_000;

pub const SleepPreset = enum(u8) {
    off = 0,
    min_15 = 15,
    min_30 = 30,
    min_45 = 45,
    min_60 = 60,
    min_90 = 90,
    end_of_track = 255,

    pub fn label(self: SleepPreset) []const u8 {
        return switch (self) {
            .off => "Off",
            .min_15 => "15 min",
            .min_30 => "30 min",
            .min_45 => "45 min",
            .min_60 => "60 min",
            .min_90 => "90 min",
            .end_of_track => "End of Track",
        };
    }

    pub fn durationMs(self: SleepPreset) u32 {
        return switch (self) {
            .off, .end_of_track => 0,
            .min_15 => 15 * 60 * 1_000,
            .min_30 => 30 * 60 * 1_000,
            .min_45 => 45 * 60 * 1_000,
            .min_60 => 60 * 60 * 1_000,
            .min_90 => 90 * 60 * 1_000,
        };
    }

    pub fn next(self: SleepPreset) SleepPreset {
        return switch (self) {
            .off => .min_15,
            .min_15 => .min_30,
            .min_30 => .min_45,
            .min_45 => .min_60,
            .min_60 => .min_90,
            .min_90 => .end_of_track,
            .end_of_track => .off,
        };
    }
};

pub const SleepTickAction = enum(u8) {
    idle,
    active,
    fading,
    pause_now,
};

pub const SleepTimer = struct {
    preset: SleepPreset = .off,
    remaining_ms: u32 = 0,
    fade_window_ms: u32 = default_sleep_fade_ms,
    expired: bool = false,

    pub fn setPreset(self: *SleepTimer, preset: SleepPreset) void {
        self.preset = preset;
        self.remaining_ms = preset.durationMs();
        self.expired = false;
    }

    pub fn cancel(self: *SleepTimer) void {
        self.setPreset(.off);
    }

    pub fn isActive(self: *const SleepTimer) bool {
        return self.preset != .off and !self.expired;
    }

    pub fn tick(self: *SleepTimer, dt_ms: u32) SleepTickAction {
        if (self.preset == .off or self.expired) return .idle;
        if (self.preset == .end_of_track) return .active;
        if (dt_ms >= self.remaining_ms) {
            self.remaining_ms = 0;
            self.expired = true;
            return .pause_now;
        }
        self.remaining_ms -= dt_ms;
        if (self.fade_window_ms > 0 and self.remaining_ms <= self.fade_window_ms) {
            return .fading;
        }
        return .active;
    }

    /// Call on track boundary; returns `true` when `.end_of_track` should pause now.
    pub fn onTrackEnded(self: *SleepTimer) bool {
        if (self.preset == .end_of_track and !self.expired) {
            self.expired = true;
            self.preset = .off;
            return true;
        }
        return false;
    }

    /// Linear fade multiplier in Q15 (`32768` = unity, `0` = silent).
    pub fn fadeGainQ15(self: *const SleepTimer) u16 {
        if (self.expired) return 0;
        if (self.preset == .off or self.preset == .end_of_track) return 32_768;
        if (self.fade_window_ms == 0 or self.remaining_ms >= self.fade_window_ms) return 32_768;
        const scaled: u64 = (@as(u64, self.remaining_ms) * 32_768) / @as(u64, self.fade_window_ms);
        return @intCast(@min(scaled, 32_768));
    }

    /// Linear fade multiplier in Q30 (`1 << 30` = unity) for `audio_dsp_pro.DspProChain`.
    pub fn fadeGainQ30(self: *const SleepTimer) i32 {
        return @as(i32, self.fadeGainQ15()) << 15;
    }
};

// ============================================================================
// 4. Pocket Hold Lock State Machine
// ============================================================================

pub const HoldLockMode = enum(u8) {
    unlocked = 0,
    locked_all = 1,
    locked_allow_volume = 2,
};

pub const HoldInputEvent = enum(u8) {
    touch,
    page_prev,
    page_next,
    vol_up,
    vol_down,
    cam_shutter,
    power_short,
    power_long,
    vol_chord,
    hold_switch_toggle,
};

pub const HoldFilterResult = struct {
    allowed: bool,
    unlocked_by_gesture: bool = false,
    locked_by_switch: bool = false,
};

pub const PocketHoldLock = struct {
    mode: HoldLockMode = .unlocked,
    allow_volume_when_locked: bool = false,
    unlock_double_tap_ms: u64 = 600,
    last_power_tap_ms: ?u64 = null,
    ignored_events: u32 = 0,

    pub fn isLocked(self: *const PocketHoldLock) bool {
        return self.mode != .unlocked;
    }

    pub fn lock(self: *PocketHoldLock, allow_volume: bool) void {
        self.allow_volume_when_locked = allow_volume;
        self.mode = if (allow_volume) .locked_allow_volume else .locked_all;
        self.last_power_tap_ms = null;
    }

    pub fn unlock(self: *PocketHoldLock) void {
        self.mode = .unlocked;
        self.last_power_tap_ms = null;
    }

    pub fn toggle(self: *PocketHoldLock) void {
        if (self.isLocked()) {
            self.unlock();
        } else {
            self.lock(self.allow_volume_when_locked);
        }
    }

    pub fn setAllowVolume(self: *PocketHoldLock, allow: bool) void {
        self.allow_volume_when_locked = allow;
        if (self.isLocked()) {
            self.mode = if (allow) .locked_allow_volume else .locked_all;
        }
    }

    /// Filters touch/button input while pocket hold is engaged.
    /// Power long-press, Power double-tap within `unlock_double_tap_ms`, or
    /// `hold_switch_toggle` cleanly unlocks.
    pub fn filterEvent(self: *PocketHoldLock, ev: HoldInputEvent, now_ms: u64) HoldFilterResult {
        if (ev == .hold_switch_toggle) {
            if (self.isLocked()) {
                self.unlock();
                return .{ .allowed = true, .unlocked_by_gesture = true };
            }
            self.lock(self.allow_volume_when_locked);
            return .{ .allowed = true, .locked_by_switch = true };
        }

        if (!self.isLocked()) {
            return .{ .allowed = true };
        }

        switch (ev) {
            .power_long => {
                self.unlock();
                return .{ .allowed = true, .unlocked_by_gesture = true };
            },
            .power_short => {
                if (self.last_power_tap_ms) |prev| {
                    if (now_ms >= prev and (now_ms - prev) <= self.unlock_double_tap_ms) {
                        self.unlock();
                        return .{ .allowed = true, .unlocked_by_gesture = true };
                    }
                }
                self.last_power_tap_ms = now_ms;
                return .{ .allowed = true };
            },
            .vol_up, .vol_down => {
                if (self.mode == .locked_allow_volume) {
                    return .{ .allowed = true };
                }
                self.ignored_events +|= 1;
                return .{ .allowed = false };
            },
            .touch, .page_prev, .page_next, .cam_shutter, .vol_chord => {
                self.ignored_events +|= 1;
                return .{ .allowed = false };
            },
            .hold_switch_toggle => unreachable,
        }
    }
};

// ============================================================================
// 5. Real `WavClipWriter` for `/RECORDINGS/REC_0001.WAV` (zero-heap RIFF/WAVE)
// ============================================================================

pub const recordings_dir = "/RECORDINGS";
pub const wav_header_size: usize = 44;
pub const max_clip_index: u16 = 9_999;
pub const max_riff_data_bytes: u32 = std.math.maxInt(u32) - 36;

pub const WavWriteError = error{
    InvalidChannels,
    InvalidBitDepth,
    InvalidSampleRate,
    InvalidClipIndex,
    ClipIndexExhausted,
    UnalignedPcmBytes,
    DataSizeOverflow,
    AlreadyFinalized,
    NotStarted,
    IoFailed,
    BufferTooSmall,
};

pub const WavConfig = struct {
    sample_rate_hz: u32 = 48_000,
    channels: u8 = 2,
    bits_per_sample: u8 = 16,

    pub fn validate(self: WavConfig) WavWriteError!void {
        if (self.channels != 1 and self.channels != 2) return error.InvalidChannels;
        if (self.bits_per_sample != 16 and self.bits_per_sample != 24) return error.InvalidBitDepth;
        if (self.sample_rate_hz < 8_000 or self.sample_rate_hz > 192_000) return error.InvalidSampleRate;
    }

    pub fn bytesPerSample(self: WavConfig) u16 {
        return @as(u16, self.bits_per_sample) / 8;
    }

    pub fn blockAlign(self: WavConfig) u16 {
        return self.bytesPerSample() * @as(u16, self.channels);
    }

    pub fn byteRate(self: WavConfig) u32 {
        return self.sample_rate_hz * @as(u32, self.blockAlign());
    }
};

/// Formats an 8.3 sequential clip filename `"REC_0001.WAV"`..`"REC_9999.WAV"`.
pub fn formatClipName(index: u16, out: *[12]u8) WavWriteError![]const u8 {
    if (index == 0 or index > max_clip_index) return error.InvalidClipIndex;
    return std.fmt.bufPrint(out, "REC_{d:0>4}.WAV", .{index}) catch return error.BufferTooSmall;
}

/// Formats full path `"/RECORDINGS/REC_0001.WAV"`..`"/RECORDINGS/REC_9999.WAV"`.
pub fn formatClipPath(index: u16, out: *[24]u8) WavWriteError![]const u8 {
    if (index == 0 or index > max_clip_index) return error.InvalidClipIndex;
    return std.fmt.bufPrint(out, "/RECORDINGS/REC_{d:0>4}.WAV", .{index}) catch return error.BufferTooSmall;
}

/// Parses `"REC_NNNN.WAV"` (case-insensitive) into `1..9999`, or `null`.
pub fn parseClipIndex(name: []const u8) ?u16 {
    if (name.len != 12) return null;
    if (!std.ascii.eqlIgnoreCase(name[0..4], "REC_")) return null;
    if (!std.ascii.eqlIgnoreCase(name[8..12], ".WAV")) return null;
    var val: u16 = 0;
    for (name[4..8]) |ch| {
        if (ch < '0' or ch > '9') return null;
        val = val * 10 + @as(u16, ch - '0');
    }
    return if (val == 0 or val > max_clip_index) null else val;
}

/// Scans existing directory filenames and picks the next sequential index `1..9999`.
pub fn nextClipIndex(existing_names: []const []const u8) WavWriteError!u16 {
    var highest: u16 = 0;
    for (existing_names) |name| {
        if (parseClipIndex(name)) |idx| {
            if (idx > highest) highest = idx;
        }
    }
    if (highest >= max_clip_index) return error.ClipIndexExhausted;
    return highest + 1;
}

/// Builds a valid 44-byte RIFF/WAVE integer PCM header (`format = 1`).
pub fn buildWavHeader(cfg: WavConfig, data_bytes: u32, out: *[wav_header_size]u8) WavWriteError!void {
    try cfg.validate();
    if (data_bytes > max_riff_data_bytes) return error.DataSizeOverflow;
    const riff_size: u32 = 36 + data_bytes;
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], riff_size, .little);
    @memcpy(out[8..12], "WAVE");
    @memcpy(out[12..16], "fmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, out[22..24], cfg.channels, .little);
    std.mem.writeInt(u32, out[24..28], cfg.sample_rate_hz, .little);
    std.mem.writeInt(u32, out[28..32], cfg.byteRate(), .little);
    std.mem.writeInt(u16, out[32..34], cfg.blockAlign(), .little);
    std.mem.writeInt(u16, out[34..36], cfg.bits_per_sample, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_bytes, .little);
}

pub const WriteSink = struct {
    ctx: ?*anyopaque = null,
    writeAt: *const fn (ctx: ?*anyopaque, offset: u32, bytes: []const u8) WavWriteError!void,
};

/// Zero-heap caller-slice sink for RAM staging or host tests.
pub const SliceSink = struct {
    buf: []u8,
    high_water: usize = 0,

    pub fn sink(self: *SliceSink) WriteSink {
        return .{ .ctx = @ptrCast(self), .writeAt = writeAtImpl };
    }

    pub fn written(self: *const SliceSink) []const u8 {
        return self.buf[0..self.high_water];
    }

    fn writeAtImpl(ctx: ?*anyopaque, offset: u32, bytes: []const u8) WavWriteError!void {
        const self: *SliceSink = @ptrCast(@alignCast(ctx.?));
        const off: usize = offset;
        const end = std.math.add(usize, off, bytes.len) catch return error.BufferTooSmall;
        if (end > self.buf.len) return error.BufferTooSmall;
        @memcpy(self.buf[off..end], bytes);
        if (end > self.high_water) self.high_water = end;
    }
};

pub const FinalizeStats = struct {
    total_bytes: u32,
    data_bytes: u32,
    frames_written: u32,
    duration_ms: u32,
};

pub const WavClipWriter = struct {
    cfg: WavConfig,
    max_data_bytes: u32,
    data_bytes_written: u32 = 0,
    started: bool = false,
    finalized: bool = false,

    pub fn init(cfg: WavConfig, max_data_bytes: u32) WavWriteError!WavClipWriter {
        try cfg.validate();
        if (max_data_bytes > max_riff_data_bytes) return error.DataSizeOverflow;
        return .{
            .cfg = cfg,
            .max_data_bytes = max_data_bytes,
        };
    }

    /// Writes the initial 44-byte placeholder RIFF/WAVE header at file offset 0.
    pub fn begin(self: *WavClipWriter, sink: WriteSink) WavWriteError!void {
        if (self.finalized) return error.AlreadyFinalized;
        var hdr: [wav_header_size]u8 = undefined;
        try buildWavHeader(self.cfg, 0, &hdr);
        try sink.writeAt(sink.ctx, 0, &hdr);
        self.data_bytes_written = 0;
        self.started = true;
    }

    /// Appends block-aligned raw PCM bytes with checked overflow.
    pub fn appendPcmBytes(self: *WavClipWriter, sink: WriteSink, pcm_bytes: []const u8) WavWriteError!usize {
        if (!self.started) return error.NotStarted;
        if (self.finalized) return error.AlreadyFinalized;
        if (pcm_bytes.len == 0) return 0;
        const align_b: usize = self.cfg.blockAlign();
        if ((pcm_bytes.len % align_b) != 0) return error.UnalignedPcmBytes;
        if (pcm_bytes.len > max_riff_data_bytes) return error.DataSizeOverflow;

        const add_len: u32 = @intCast(pcm_bytes.len);
        const next_data = std.math.add(u32, self.data_bytes_written, add_len) catch return error.DataSizeOverflow;
        if (next_data > self.max_data_bytes or next_data > max_riff_data_bytes) {
            return error.DataSizeOverflow;
        }
        const file_off: u32 = @as(u32, wav_header_size) + self.data_bytes_written;
        try sink.writeAt(sink.ctx, file_off, pcm_bytes);
        self.data_bytes_written = next_data;
        return pcm_bytes.len;
    }

    /// Packs SSIE1 left-justified 32-bit stereo PCM frames (`[2]i32`) into
    /// 16-bit or 24-bit mono/stereo WAV bytes using a fixed stack staging buffer.
    pub fn appendFramesI32(self: *WavClipWriter, sink: WriteSink, frames: []const [2]i32) WavWriteError!usize {
        if (!self.started) return error.NotStarted;
        if (self.finalized) return error.AlreadyFinalized;
        var scratch: [192]u8 = undefined; // divisible by 2, 3, 4, and 6
        const frame_bytes: usize = self.cfg.blockAlign();
        var total_written: usize = 0;
        var i: usize = 0;

        while (i < frames.len) {
            var pos: usize = 0;
            while (i < frames.len and pos + frame_bytes <= scratch.len) : (i += 1) {
                const fl = frames[i][0];
                const fr = frames[i][1];
                if (self.cfg.bits_per_sample == 16) {
                    const sl: i16 = @intCast(fl >> 16);
                    std.mem.writeInt(i16, scratch[pos..][0..2], sl, .little);
                    pos += 2;
                    if (self.cfg.channels == 2) {
                        const sr: i16 = @intCast(fr >> 16);
                        std.mem.writeInt(i16, scratch[pos..][0..2], sr, .little);
                        pos += 2;
                    }
                } else {
                    const ul: u32 = @bitCast(fl);
                    scratch[pos] = @truncate(ul >> 8);
                    scratch[pos + 1] = @truncate(ul >> 16);
                    scratch[pos + 2] = @truncate(ul >> 24);
                    pos += 3;
                    if (self.cfg.channels == 2) {
                        const ur: u32 = @bitCast(fr);
                        scratch[pos] = @truncate(ur >> 8);
                        scratch[pos + 1] = @truncate(ur >> 16);
                        scratch[pos + 2] = @truncate(ur >> 24);
                        pos += 3;
                    }
                }
            }
            total_written += try self.appendPcmBytes(sink, scratch[0..pos]);
        }
        return total_written;
    }

    /// Patches `riff_size` (offset 4) and `data_size` (offset 40) in-place.
    pub fn finalize(self: *WavClipWriter, sink: WriteSink) WavWriteError!FinalizeStats {
        if (!self.started) return error.NotStarted;
        if (self.finalized) return error.AlreadyFinalized;
        const riff_size: u32 = 36 + self.data_bytes_written;
        var riff_buf: [4]u8 = undefined;
        var data_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &riff_buf, riff_size, .little);
        std.mem.writeInt(u32, &data_buf, self.data_bytes_written, .little);
        try sink.writeAt(sink.ctx, 4, &riff_buf);
        try sink.writeAt(sink.ctx, 40, &data_buf);
        self.finalized = true;

        const frames: u32 = self.data_bytes_written / @as(u32, self.cfg.blockAlign());
        const dur_ms: u64 = (@as(u64, frames) * 1_000) / @as(u64, self.cfg.sample_rate_hz);
        return .{
            .total_bytes = @as(u32, wav_header_size) + self.data_bytes_written,
            .data_bytes = self.data_bytes_written,
            .frames_written = frames,
            .duration_ms = @intCast(@min(dur_ms, std.math.maxInt(u32))),
        };
    }
};

test "shuffle queue produces deterministic complete permutation and handles repeat and A/B loop" {
    const q1 = ShuffleQueue.init(16, 0x1234_5678, true);
    const q2 = ShuffleQueue.init(16, 0x1234_5678, true);
    try std.testing.expectEqualSlices(u16, q1.orderSlice(), q2.orderSlice());

    var seen: [16]bool = @splat(false);
    var moved: usize = 0;
    for (q1.orderSlice(), 0..) |idx, pos| {
        try std.testing.expect(idx < 16);
        try std.testing.expect(!seen[idx]);
        seen[idx] = true;
        if (idx != pos) moved += 1;
    }
    try std.testing.expect(moved > 0);

    var q = ShuffleQueue.init(4, 42, false);
    q.setEnabled(true, 2, 99);
    try std.testing.expectEqual(@as(?u16, 2), q.currentTrack());
    try std.testing.expectEqual(@as(?u16, 2), q.advance(.one));
    _ = q.advance(.all);
    _ = q.advance(.all);
    _ = q.advance(.all);
    try std.testing.expectEqual(@as(?u16, 2), q.advance(.all));

    var ab = AbLoopState{};
    try std.testing.expectError(AbLoopError.MissingMarkA, ab.setB(5_000));
    try ab.toggleStep(2_000);
    try std.testing.expectError(AbLoopError.InvalidRange, ab.setB(2_000));
    try ab.toggleStep(8_000);
    try std.testing.expect(ab.active);
    try std.testing.expectEqual(@as(?u32, null), ab.shouldSeekToA(7_999));
    try std.testing.expectEqual(@as(?u32, 2_000), ab.shouldSeekToA(8_000));
    try ab.toggleStep(9_000);
    try std.testing.expect(!ab.active);
}

test "FAVS.M3U favorites store roundtrips cleanly and rejects malformed playlists" {
    var store = FavoritesStore{};
    const path_a = "/MUSIC/01_Bach.FLAC";
    const path_b = "/MUSIC/02_Miles.WAV";

    try std.testing.expect(try store.add(path_a));
    try std.testing.expect(!try store.add("/music/01_bach.flac"));
    try std.testing.expect(try store.toggle(path_b));
    try std.testing.expectEqual(@as(usize, 2), store.count());
    try std.testing.expect(store.contains(path_a));
    try std.testing.expect(store.contains("/music/02_miles.wav"));

    var buf: [max_favs_serialized_bytes]u8 = undefined;
    const encoded = try store.encode(&buf);
    try std.testing.expect(std.mem.startsWith(u8, encoded, "#EXTM3U\n"));
    try std.testing.expect(std.mem.indexOf(u8, encoded, "/MUSIC/01_Bach.FLAC\n") != null);

    var decoded = FavoritesStore{};
    try FavoritesStore.decodeInto(encoded, &decoded);
    try std.testing.expectEqual(@as(usize, 2), decoded.count());
    try std.testing.expectEqualStrings(path_a, decoded.entryAt(0).?);
    try std.testing.expectEqualStrings(path_b, decoded.entryAt(1).?);

    // Missing #EXTM3U header, duplicate paths, and path traversal rejected cleanly.
    try std.testing.expectError(FavError.InvalidFormat, FavoritesStore.decodeInto("/MUSIC/01_Bach.FLAC\n", &decoded));
    try std.testing.expectError(FavError.DuplicateEntry, FavoritesStore.decodeInto("#EXTM3U\n/MUSIC/a.wav\n/music/A.WAV\n", &decoded));
    try std.testing.expectError(FavError.InvalidPath, FavoritesStore.decodeInto("#EXTM3U\n/MUSIC/../secret.wav\n", &decoded));
    // Prior decoded store preserved on error.
    try std.testing.expectEqual(@as(usize, 2), decoded.count());

    try std.testing.expect(!try store.toggle(path_a));
    try std.testing.expect(!store.contains(path_a));
    try std.testing.expectEqual(@as(usize, 1), store.count());
}

test "sleep timer fades smoothly in final 30 s and triggers pause on expiry or end of track" {
    var st = SleepTimer{};
    st.setPreset(.min_15);
    try std.testing.expectEqual(@as(u16, 32_768), st.fadeGainQ15());

    // Advance 14 min 30 s -> enters 30 s fade window.
    try std.testing.expectEqual(SleepTickAction.fading, st.tick(14 * 60 * 1_000 + 30 * 1_000));
    try std.testing.expectEqual(@as(u16, 32_768), st.fadeGainQ15());

    // Advance 15 s -> half fade (~16384).
    try std.testing.expectEqual(SleepTickAction.fading, st.tick(15_000));
    try std.testing.expectEqual(@as(u16, 16_384), st.fadeGainQ15());

    // Advance final 15 s -> pause_now and zero gain.
    try std.testing.expectEqual(SleepTickAction.pause_now, st.tick(15_000));
    try std.testing.expectEqual(@as(u16, 0), st.fadeGainQ15());

    st.setPreset(.end_of_track);
    try std.testing.expectEqual(SleepTickAction.active, st.tick(60_000));
    try std.testing.expect(st.onTrackEnded());
    try std.testing.expect(!st.onTrackEnded());
}

test "pocket hold lock blocks touch and non-power buttons, allows volume option, and unlocks cleanly" {
    var hold = PocketHoldLock{};
    hold.lock(false);
    try std.testing.expect(!hold.filterEvent(.touch, 100).allowed);
    try std.testing.expect(!hold.filterEvent(.page_next, 120).allowed);
    try std.testing.expect(!hold.filterEvent(.vol_up, 140).allowed);
    try std.testing.expectEqual(@as(u32, 3), hold.ignored_events);

    // Optional volume-allowed mode passes vol_up/vol_down while still blocking touch.
    hold.setAllowVolume(true);
    try std.testing.expect(hold.filterEvent(.vol_up, 200).allowed);
    try std.testing.expect(hold.filterEvent(.vol_down, 220).allowed);
    try std.testing.expect(!hold.filterEvent(.touch, 240).allowed);

    // Power double-tap within 600 ms unlocks cleanly.
    const tap1 = hold.filterEvent(.power_short, 1_000);
    try std.testing.expect(tap1.allowed and !tap1.unlocked_by_gesture);
    const tap2 = hold.filterEvent(.power_short, 1_350);
    try std.testing.expect(tap2.allowed and tap2.unlocked_by_gesture);
    try std.testing.expect(!hold.isLocked());
    try std.testing.expect(hold.filterEvent(.touch, 1_400).allowed);

    // Hold switch toggle locks and power_long unlocks.
    try std.testing.expect(hold.filterEvent(.hold_switch_toggle, 2_000).locked_by_switch);
    try std.testing.expect(hold.isLocked());
    try std.testing.expect(hold.filterEvent(.power_long, 3_500).unlocked_by_gesture);
    try std.testing.expect(!hold.isLocked());
}

test "WavClipWriter generates sequential 8.3 names and roundtrips 16-bit and 24-bit WAV via wav_parser" {
    var name_buf: [12]u8 = undefined;
    var path_buf: [24]u8 = undefined;
    const existing = [_][]const u8{ "README.TXT", "REC_0001.WAV", "rec_0007.wav", "REC_0003.WAV" };
    const next_idx = try nextClipIndex(&existing);
    try std.testing.expectEqual(@as(u16, 8), next_idx);
    try std.testing.expectEqualStrings("REC_0008.WAV", try formatClipName(next_idx, &name_buf));
    try std.testing.expectEqualStrings("/RECORDINGS/REC_0008.WAV", try formatClipPath(next_idx, &path_buf));
    try std.testing.expectError(WavWriteError.ClipIndexExhausted, nextClipIndex(&.{"REC_9999.WAV"}));

    // 16-bit stereo 48 kHz roundtrip through wav_parser.
    var raw16: [256]u8 = @splat(0);
    var sink16 = SliceSink{ .buf = &raw16 };
    var w16 = try WavClipWriter.init(.{ .sample_rate_hz = 48_000, .channels = 2, .bits_per_sample = 16 }, 128);
    try w16.begin(sink16.sink());
    const frames16 = [_][2]i32{
        .{ 0x7FFF_0000, -0x8000_0000 },
        .{ 0x1234_0000, -0x2345_0000 },
    };
    _ = try w16.appendFramesI32(sink16.sink(), &frames16);
    try std.testing.expectError(WavWriteError.UnalignedPcmBytes, w16.appendPcmBytes(sink16.sink(), &.{ 1, 2, 3 }));
    const stats16 = try w16.finalize(sink16.sink());
    try std.testing.expectEqual(@as(u32, 44 + 8), stats16.total_bytes);
    try std.testing.expectEqual(@as(u32, 2), stats16.frames_written);

    const parsed16 = try wav_parser.parseWavHeader(sink16.written());
    try std.testing.expectEqual(@as(u32, 48_000), parsed16.sample_rate_hz);
    try std.testing.expectEqual(@as(u16, 2), parsed16.channels);
    try std.testing.expectEqual(@as(u16, 16), parsed16.bits_per_sample);
    const f16_0 = wav_parser.readPcmFrameI32(parsed16, sink16.written(), 0).?;
    try std.testing.expectEqual(@as(i32, 0x7FFF_0000), f16_0.left);
    try std.testing.expectEqual(@as(i32, -0x8000_0000), f16_0.right);

    // 24-bit mono 48 kHz roundtrip + overflow guard.
    var raw24: [256]u8 = @splat(0);
    var sink24 = SliceSink{ .buf = &raw24 };
    var w24 = try WavClipWriter.init(.{ .sample_rate_hz = 48_000, .channels = 1, .bits_per_sample = 24 }, 6);
    try w24.begin(sink24.sink());
    const frames24 = [_][2]i32{
        .{ 0x7FFF_FF00, 0 },
        .{ -0x0001_0000, 0 },
    };
    _ = try w24.appendFramesI32(sink24.sink(), &frames24);
    try std.testing.expectError(WavWriteError.DataSizeOverflow, w24.appendPcmBytes(sink24.sink(), &.{ 0, 0, 0 }));
    const stats24 = try w24.finalize(sink24.sink());
    try std.testing.expectEqual(@as(u32, 44 + 6), stats24.total_bytes);

    const parsed24 = try wav_parser.parseWavHeader(sink24.written());
    try std.testing.expectEqual(@as(u16, 1), parsed24.channels);
    try std.testing.expectEqual(@as(u16, 24), parsed24.bits_per_sample);
    const f24_0 = wav_parser.readPcmFrameI32(parsed24, sink24.written(), 0).?;
    try std.testing.expectEqual(@as(i32, 0x7FFF_FF00), f24_0.left);
    try std.testing.expectEqual(@as(i32, 0x7FFF_FF00), f24_0.right);
}
