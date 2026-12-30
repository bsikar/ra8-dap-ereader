//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Bounded SD-card photo capture store and gallery browse/delete state machine
//! for the first-party rear camera app (RPi Cam 3 / IMX708 + DW9807).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const sensor = @import("sensor.zig");

pub const max_photos: usize = 64;
pub const max_path_len: usize = 48;
pub const min_free_kb_for_capture: u32 = 2048;
pub const viewer_buf_bytes: usize = 20 * 1024;

pub const PhotoPixels = struct {
    pixels: []const u8 = &.{},
    width: u16 = 0,
    height: u16 = 0,

    pub fn isValid(self: PhotoPixels) bool {
        if (self.width == 0 or self.height == 0) return false;
        const need: usize = @as(usize, self.width) * @as(usize, self.height);
        return self.pixels.len >= need;
    }
};

pub const PhotoEntry = struct {
    id: u32 = 0,
    path_buf: [max_path_len]u8 = @splat(0),
    path_len: u8 = 0,
    width: u16 = 0,
    height: u16 = 0,
    size_kb: u32 = 0,
    ev_thirds: i8 = 0,
    mono_filter: sensor.MonoFilter = .standard,
    flash_fired: bool = false,
    timestamp_s: u64 = 0,
    thumbnail: ?[]const u8 = null,
    thumb_w: u16 = 0,
    thumb_h: u16 = 0,

    pub fn path(self: *const PhotoEntry) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Clean filename without directory prefix (e.g. `"/DCIM/RA8CAM/IMG_0001.JPG"` -> `"IMG_0001.JPG"`).
    pub fn displayName(self: *const PhotoEntry) []const u8 {
        const full = self.path();
        if (std.mem.lastIndexOfScalar(u8, full, '/')) |idx| {
            if (idx + 1 < full.len) return full[idx + 1 ..];
        }
        return full;
    }

    pub fn hasThumbnail(self: *const PhotoEntry) bool {
        const t = self.thumbnail orelse return false;
        return self.thumb_w > 0 and self.thumb_h > 0 and t.len >= @as(usize, self.thumb_w) * self.thumb_h;
    }
};

pub const StorageStatus = struct {
    sd_mounted: bool = false,
    free_kb: u32 = 0,
};

pub const CaptureError = error{
    CaptureUnavailable,
    SdNotMounted,
    StorageFull,
    GalleryFull,
};

pub const CaptureRequest = struct {
    path: []const u8,
    resolution: sensor.CaptureResolution,
    ev_thirds: i8,
    flash_fired: bool,
    timestamp_s: u64,
    mono_filter: sensor.MonoFilter = .standard,
    /// Optional out-pointers filled by the capture sink with the TRUE encoded JPEG dimensions.
    out_actual_width: ?*u16 = null,
    out_actual_height: ?*u16 = null,
};

pub const LoadError = error{
    NoPhotoSelected,
    SdNotMounted,
    LoaderUnavailable,
    InvalidPhoto,
    LoadFailed,
};

pub const DeleteError = error{
    NotPending,
    NoPhotoSelected,
    SdNotMounted,
    DeleteUnavailable,
    DeleteFailed,
};

/// Real capture + FAT32 SD write callback required to persist photos honestly.
pub const CaptureSink = struct {
    ctx: ?*anyopaque = null,
    write_fn: *const fn (ctx: ?*anyopaque, req: CaptureRequest) CaptureError!u32,
};

/// Zero-heap SD photo pixel loader callback (`path`, caller scratch buffer -> `PhotoPixels`).
pub const PhotoLoaderHook = struct {
    ctx: ?*anyopaque = null,
    load_photo_fn: *const fn (?*anyopaque, []const u8, []u8) anyerror!PhotoPixels,
};

/// Zero-heap SD photo delete callback (`path` -> updated `free_kb` on SD card).
pub const PhotoDeleteHook = struct {
    ctx: ?*anyopaque = null,
    delete_photo_fn: *const fn (?*anyopaque, []const u8) anyerror!u32,
};

pub const Gallery = struct {
    entries: [max_photos]PhotoEntry = @splat(.{}),
    count: usize = 0,
    next_photo_id: u32 = 1,
    selected_index: usize = 0,
    delete_confirm_pending: bool = false,
    storage: StorageStatus = .{},
    capture_sink: ?CaptureSink = null,
    photo_loader: ?PhotoLoaderHook = null,
    photo_delete: ?PhotoDeleteHook = null,
    viewer_scratch: ?[]u8 = null,
    viewer_buf: [viewer_buf_bytes]u8 = @splat(0),
    viewer_entry_id: ?u32 = null,
    viewer_external_pixels: ?[]const u8 = null,
    viewer_pixels_offset: usize = 0,
    viewer_pixels_len: usize = 0,
    viewer_w: u16 = 0,
    viewer_h: u16 = 0,
    viewer_load_failed: bool = false,

    pub fn init() Gallery {
        return .{};
    }

    pub fn attachCaptureSink(self: *Gallery, sink: ?CaptureSink) void {
        self.capture_sink = sink;
    }

    pub fn attachPhotoLoader(self: *Gallery, hook: ?PhotoLoaderHook) void {
        self.photo_loader = hook;
    }

    pub fn attachPhotoDelete(self: *Gallery, hook: ?PhotoDeleteHook) void {
        self.photo_delete = hook;
    }

    pub fn attachViewerScratch(self: *Gallery, scratch: ?[]u8) void {
        self.viewer_scratch = scratch;
        self.clearViewer();
    }

    pub fn clearViewer(self: *Gallery) void {
        self.viewer_entry_id = null;
        self.viewer_external_pixels = null;
        self.viewer_pixels_offset = 0;
        self.viewer_pixels_len = 0;
        self.viewer_w = 0;
        self.viewer_h = 0;
        self.viewer_load_failed = false;
    }

    pub fn viewerPixelsForId(self: *const Gallery, id: u32) ?PhotoPixels {
        const vid = self.viewer_entry_id orelse return null;
        if (vid != id or self.viewer_w == 0 or self.viewer_h == 0 or self.viewer_pixels_len == 0) {
            return null;
        }
        const need: usize = @as(usize, self.viewer_w) * @as(usize, self.viewer_h);
        if (self.viewer_pixels_len < need) return null;
        if (self.viewer_external_pixels) |ext| {
            if (ext.len < need) return null;
            return .{
                .pixels = ext[0..need],
                .width = self.viewer_w,
                .height = self.viewer_h,
            };
        }
        const buf: []const u8 = self.viewer_scratch orelse &self.viewer_buf;
        if (self.viewer_pixels_offset > buf.len or buf.len - self.viewer_pixels_offset < need) {
            return null;
        }
        return .{
            .pixels = buf[self.viewer_pixels_offset .. self.viewer_pixels_offset + need],
            .width = self.viewer_w,
            .height = self.viewer_h,
        };
    }

    pub fn viewerPixels(self: *const Gallery) ?PhotoPixels {
        const cur = self.current() orelse return null;
        return self.viewerPixelsForId(cur.id);
    }

    pub fn selectPhoto(self: *Gallery, idx: usize) bool {
        if (idx >= self.count) return false;
        self.delete_confirm_pending = false;
        if (self.selected_index != idx) {
            self.selected_index = idx;
            self.viewer_load_failed = false;
        }
        return true;
    }

    pub fn loadSelectedPhoto(self: *Gallery) LoadError!PhotoPixels {
        if (self.count == 0 or self.selected_index >= self.count) {
            self.clearViewer();
            return error.NoPhotoSelected;
        }
        if (!self.storage.sd_mounted) {
            self.clearViewer();
            return error.SdNotMounted;
        }
        const hook = self.photo_loader orelse return error.LoaderUnavailable;
        const dst: []u8 = self.viewer_scratch orelse &self.viewer_buf;
        const entry = &self.entries[self.selected_index];

        const px = hook.load_photo_fn(hook.ctx, entry.path(), dst) catch |err| {
            self.clearViewer();
            self.viewer_load_failed = true;
            return switch (err) {
                error.SdNotMounted, error.CardNotPresent, error.NotMounted, error.HotEjectLatched => error.SdNotMounted,
                else => error.LoadFailed,
            };
        };
        if (!px.isValid()) {
            self.clearViewer();
            self.viewer_load_failed = true;
            return error.InvalidPhoto;
        }

        const need: usize = @as(usize, px.width) * @as(usize, px.height);
        const dst_start = @intFromPtr(dst.ptr);
        const dst_end = dst_start + dst.len;
        const px_start = @intFromPtr(px.pixels.ptr);
        const px_end = px_start + need;

        self.clearViewer();
        if (px_start >= dst_start and px_end >= px_start and px_end <= dst_end) {
            self.viewer_pixels_offset = px_start - dst_start;
            self.viewer_pixels_len = need;
            self.viewer_external_pixels = null;
        } else if (need <= dst.len) {
            @memcpy(dst[0..need], px.pixels[0..need]);
            self.viewer_pixels_offset = 0;
            self.viewer_pixels_len = need;
            self.viewer_external_pixels = null;
        } else {
            self.viewer_external_pixels = px.pixels[0..need];
            self.viewer_pixels_offset = 0;
            self.viewer_pixels_len = need;
        }
        self.viewer_entry_id = entry.id;
        self.viewer_w = px.width;
        self.viewer_h = px.height;
        self.viewer_load_failed = false;
        if (entry.width == 0 or entry.height == 0) {
            entry.width = px.width;
            entry.height = px.height;
        }
        return self.viewerPixels().?;
    }

    /// Seeds the zero-heap viewer buffer with a freshly captured live preview frame
    /// so the shutter deck and gallery show a thumbnail immediately without reboot.
    pub fn cacheCapturedPreview(self: *Gallery, entry_id: u32, pixels: []const u8, w: u16, h: u16) void {
        if (w == 0 or h == 0) return;
        const need: usize = @as(usize, w) * @as(usize, h);
        if (pixels.len < need) return;
        const dst: []u8 = self.viewer_scratch orelse &self.viewer_buf;
        if (need > dst.len) return;
        @memcpy(dst[0..need], pixels[0..need]);
        self.viewer_entry_id = entry_id;
        self.viewer_external_pixels = null;
        self.viewer_pixels_offset = 0;
        self.viewer_pixels_len = need;
        self.viewer_w = w;
        self.viewer_h = h;
        self.viewer_load_failed = false;
    }

    pub fn cacheCapturedPreviewFiltered(
        self: *Gallery,
        entry_id: u32,
        pixels: []const u8,
        w: u16,
        h: u16,
        flt: sensor.MonoFilter,
        ev_thirds: i8,
    ) void {
        if (w == 0 or h == 0) return;
        const need: usize = @as(usize, w) * @as(usize, h);
        if (pixels.len < need) return;
        const dst: []u8 = self.viewer_scratch orelse &self.viewer_buf;
        if (need > dst.len) return;
        for (0..need) |i| {
            dst[i] = flt.mapLuma(pixels[i], ev_thirds, false);
        }
        self.viewer_entry_id = entry_id;
        self.viewer_external_pixels = null;
        self.viewer_pixels_offset = 0;
        self.viewer_pixels_len = need;
        self.viewer_w = w;
        self.viewer_h = h;
        self.viewer_load_failed = false;
    }

    fn writeUintZeroPad(w: *ui_gfx.fmt.SliceWriter, val: u64, min_width: usize) void {
        var tmp: [20]u8 = undefined;
        var v = val;
        var i: usize = tmp.len;
        if (v == 0) {
            i -= 1;
            tmp[i] = '0';
        } else {
            while (v > 0) : (v /= 10) {
                i -= 1;
                tmp[i] = @intCast('0' + (v % 10));
            }
        }
        const digits = tmp.len - i;
        var pad: usize = digits;
        while (pad < min_width) : (pad += 1) w.writeByte('0');
        w.writeSlice(tmp[i..]);
    }

    pub fn formatCapturePath(out: []u8, id: u32) []const u8 {
        var w = ui_gfx.fmt.SliceWriter.init(out);
        w.writeSlice("/DCIM/RA8CAM/");
        if (id <= 9999) {
            w.writeSlice("IMG_");
            writeUintZeroPad(&w, id, 4);
        } else {
            // Keep FAT32 8.3 stem strictly <= 8 chars so IMG_10000+ never collides with IMG_1000.
            w.writeByte('I');
            writeUintZeroPad(&w, id % 10_000_000, 7);
        }
        w.writeSlice(".JPG");
        return w.written();
    }

    pub fn saveCapture(
        self: *Gallery,
        res: sensor.CaptureResolution,
        ev_thirds: i8,
        flash_fired: bool,
        timestamp_s: u64,
    ) CaptureError!*const PhotoEntry {
        return self.saveCaptureWithFilter(res, ev_thirds, .standard, flash_fired, timestamp_s);
    }

    pub fn saveCaptureWithFilter(
        self: *Gallery,
        res: sensor.CaptureResolution,
        ev_thirds: i8,
        mono_filter: sensor.MonoFilter,
        flash_fired: bool,
        timestamp_s: u64,
    ) CaptureError!*const PhotoEntry {
        if (!self.storage.sd_mounted) return error.SdNotMounted;
        const sink = self.capture_sink orelse return error.CaptureUnavailable;
        const est_kb = res.estimatedJpegKb();
        if (self.storage.free_kb < min_free_kb_for_capture or self.storage.free_kb < est_kb) {
            return error.StorageFull;
        }
        if (self.count >= max_photos) return error.GalleryFull;

        const id = self.next_photo_id;
        var actual_w: u16 = res.width();
        var actual_h: u16 = res.height();
        var entry: PhotoEntry = .{
            .id = id,
            .width = actual_w,
            .height = actual_h,
            .size_kb = 0,
            .ev_thirds = ev_thirds,
            .mono_filter = mono_filter,
            .flash_fired = flash_fired,
            .timestamp_s = timestamp_s,
        };
        const formatted = formatCapturePath(&entry.path_buf, id);
        entry.path_len = @intCast(formatted.len);

        const written_kb = try sink.write_fn(sink.ctx, .{
            .path = entry.path(),
            .resolution = res,
            .ev_thirds = ev_thirds,
            .flash_fired = flash_fired,
            .timestamp_s = timestamp_s,
            .mono_filter = mono_filter,
            .out_actual_width = &actual_w,
            .out_actual_height = &actual_h,
        });
        if (written_kb > self.storage.free_kb) {
            // Best-effort cleanup of orphan file on SD if sink exceeded reported free space.
            if (self.photo_delete) |del_hook| {
                _ = del_hook.delete_photo_fn(del_hook.ctx, entry.path()) catch {};
            }
            return error.StorageFull;
        }

        if (actual_w > 0 and actual_h > 0) {
            entry.width = actual_w;
            entry.height = actual_h;
        }
        entry.size_kb = written_kb;
        self.next_photo_id = if (id == std.math.maxInt(u32)) 1 else id + 1;
        self.entries[self.count] = entry;
        self.selected_index = self.count;
        self.count += 1;
        self.storage.free_kb -= written_kb;
        self.delete_confirm_pending = false;
        return &self.entries[self.count - 1];
    }

    pub fn current(self: *const Gallery) ?*const PhotoEntry {
        if (self.count == 0 or self.selected_index >= self.count) return null;
        return &self.entries[self.selected_index];
    }

    pub fn nextPhoto(self: *Gallery) void {
        if (self.count == 0) return;
        self.delete_confirm_pending = false;
        self.viewer_load_failed = false;
        self.selected_index = (self.selected_index + 1) % self.count;
    }

    pub fn prevPhoto(self: *Gallery) void {
        if (self.count == 0) return;
        self.delete_confirm_pending = false;
        self.viewer_load_failed = false;
        self.selected_index = (self.selected_index + self.count - 1) % self.count;
    }

    pub fn requestDeleteSelected(self: *Gallery) bool {
        if (self.count == 0) return false;
        self.delete_confirm_pending = true;
        return true;
    }

    pub fn cancelDelete(self: *Gallery) void {
        self.delete_confirm_pending = false;
    }

    pub fn confirmDeleteSelected(self: *Gallery) DeleteError!u32 {
        if (!self.delete_confirm_pending) return error.NotPending;
        if (self.count == 0 or self.selected_index >= self.count) {
            self.delete_confirm_pending = false;
            return error.NoPhotoSelected;
        }
        if (!self.storage.sd_mounted) {
            self.delete_confirm_pending = false;
            return error.SdNotMounted;
        }
        const hook = self.photo_delete orelse {
            self.delete_confirm_pending = false;
            return error.DeleteUnavailable;
        };
        const updated_free_kb = hook.delete_photo_fn(hook.ctx, self.entries[self.selected_index].path()) catch |err| {
            self.delete_confirm_pending = false;
            return switch (err) {
                error.SdNotMounted, error.CardNotPresent, error.NotMounted, error.HotEjectLatched => error.SdNotMounted,
                else => error.DeleteFailed,
            };
        };

        self.clearViewer();
        var i = self.selected_index;
        while (i + 1 < self.count) : (i += 1) {
            self.entries[i] = self.entries[i + 1];
        }
        self.entries[self.count - 1] = .{};
        self.count -= 1;
        self.storage.free_kb = updated_free_kb;
        self.delete_confirm_pending = false;
        if (self.count == 0) {
            self.selected_index = 0;
        } else if (self.selected_index >= self.count) {
            self.selected_index = self.count - 1;
        }
        return updated_free_kb;
    }
};

fn testCaptureSinkWrite(_: ?*anyopaque, req: CaptureRequest) CaptureError!u32 {
    return req.resolution.estimatedJpegKb();
}

const TestDeleteState = struct {
    free_kb: u32 = 10_000,
    calls: u32 = 0,
    fail_err: ?anyerror = null,
    last_path_buf: [max_path_len]u8 = @splat(0),
    last_path_len: usize = 0,

    fn deleteFn(raw: ?*anyopaque, path: []const u8) anyerror!u32 {
        const self: *TestDeleteState = @ptrCast(@alignCast(raw orelse return error.IoFailed));
        self.calls += 1;
        const n = @min(path.len, self.last_path_buf.len);
        @memcpy(self.last_path_buf[0..n], path[0..n]);
        self.last_path_len = n;
        if (self.fail_err) |e| return e;
        return self.free_kb;
    }
};

const TestLoaderState = struct {
    calls: u32 = 0,
    fail_err: ?anyerror = null,
    fill_byte: u8 = 0x5A,
    w: u16 = 16,
    h: u16 = 12,

    fn loadFn(raw: ?*anyopaque, _: []const u8, dst: []u8) anyerror!PhotoPixels {
        const self: *TestLoaderState = @ptrCast(@alignCast(raw orelse return error.IoFailed));
        self.calls += 1;
        if (self.fail_err) |e| return e;
        const hdr = "P5\n16 12\n255\n";
        const px_len: usize = @as(usize, self.w) * @as(usize, self.h);
        if (hdr.len + px_len > dst.len) return error.BufferTooSmall;
        @memcpy(dst[0..hdr.len], hdr);
        @memset(dst[hdr.len .. hdr.len + px_len], self.fill_byte);
        return .{
            .pixels = dst[hdr.len .. hdr.len + px_len],
            .width = self.w,
            .height = self.h,
        };
    }
};

test "gallery capture save to SD, error guards, browse wrap, and two-step delete" {
    var gal = Gallery.init();
    var del_state = TestDeleteState{};
    // Default storage is honestly unmounted (0 KB free).
    try std.testing.expect(!gal.storage.sd_mounted);
    try std.testing.expectEqual(@as(u32, 0), gal.storage.free_kb);
    try std.testing.expectError(error.SdNotMounted, gal.saveCapture(.binned_1536x864, 0, false, 100));

    // Mounted SD without a capture sink honestly refuses capture.
    gal.storage.sd_mounted = true;
    gal.storage.free_kb = 10_000;
    try std.testing.expectError(error.CaptureUnavailable, gal.saveCapture(.binned_1536x864, 0, false, 100));

    gal.attachCaptureSink(.{ .write_fn = testCaptureSinkWrite });
    gal.storage.free_kb = 1000;
    try std.testing.expectError(error.StorageFull, gal.saveCapture(.binned_1536x864, 0, false, 100));

    gal.storage.free_kb = 10_000;
    const p1 = try gal.saveCapture(.binned_1536x864, 0, false, 100);
    try std.testing.expectEqualStrings("/DCIM/RA8CAM/IMG_0001.JPG", p1.path());
    try std.testing.expectEqualStrings("IMG_0001.JPG", p1.displayName());
    try std.testing.expect(!p1.hasThumbnail());
    const p2 = try gal.saveCapture(.full_4608x2592, 3, true, 105);
    try std.testing.expectEqualStrings("/DCIM/RA8CAM/IMG_0002.JPG", p2.path());
    var p10k_buf: [max_path_len]u8 = undefined;
    try std.testing.expectEqualStrings("/DCIM/RA8CAM/I0010000.JPG", Gallery.formatCapturePath(&p10k_buf, 10_000));
    var legacy_entry = PhotoEntry{};
    const leg = "/DCIM/RA8CAM/IMG_0009.PGM";
    @memcpy(legacy_entry.path_buf[0..leg.len], leg);
    legacy_entry.path_len = leg.len;
    try std.testing.expectEqualStrings("IMG_0009.PGM", legacy_entry.displayName());
    try std.testing.expectEqual(@as(usize, 2), gal.count);
    try std.testing.expectEqual(@as(usize, 1), gal.selected_index);

    gal.prevPhoto();
    const cur_first = gal.current() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), cur_first.id);

    // Two-step delete refuses unconfirmed delete and unhooked delete honestly.
    try std.testing.expectError(error.NotPending, gal.confirmDeleteSelected());
    try std.testing.expect(gal.requestDeleteSelected());
    gal.cancelDelete();
    try std.testing.expectError(error.NotPending, gal.confirmDeleteSelected());
    try std.testing.expect(gal.requestDeleteSelected());
    try std.testing.expectError(error.DeleteUnavailable, gal.confirmDeleteSelected());
    try std.testing.expectEqual(@as(usize, 2), gal.count);

    // Attach PhotoDeleteHook and confirm real delete updates free_kb from hook return value.
    const free_before = gal.storage.free_kb;
    del_state.free_kb = free_before + 220;
    gal.attachPhotoDelete(.{ .ctx = @ptrCast(&del_state), .delete_photo_fn = TestDeleteState.deleteFn });
    try std.testing.expect(gal.requestDeleteSelected());
    const updated_free = try gal.confirmDeleteSelected();
    try std.testing.expectEqual(free_before + 220, updated_free);
    try std.testing.expectEqual(@as(usize, 1), gal.count);
    try std.testing.expectEqual(free_before + 220, gal.storage.free_kb);
    try std.testing.expectEqualStrings("/DCIM/RA8CAM/IMG_0001.JPG", del_state.last_path_buf[0..del_state.last_path_len]);
    const cur_second = gal.current() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), cur_second.id);
}

test "gallery PhotoLoaderHook loads real PGM pixels, clears deleted viewer entry, and surfaces honest errors" {
    var gal = Gallery.init();
    var loader = TestLoaderState{ .fill_byte = 0x7C };
    var del_state = TestDeleteState{ .free_kb = 12_345 };

    gal.attachCaptureSink(.{ .write_fn = testCaptureSinkWrite });
    gal.attachPhotoLoader(.{ .ctx = @ptrCast(&loader), .load_photo_fn = TestLoaderState.loadFn });
    gal.attachPhotoDelete(.{ .ctx = @ptrCast(&del_state), .delete_photo_fn = TestDeleteState.deleteFn });
    gal.storage = .{ .sd_mounted = true, .free_kb = 10_000 };

    _ = try gal.saveCapture(.binned_1536x864, 0, false, 100);
    _ = try gal.saveCapture(.binned_1536x864, 0, false, 101);
    try std.testing.expect(gal.viewerPixels() == null);

    // Select photo 0 and load real PGM pixels into zero-heap viewer buffer.
    try std.testing.expect(gal.selectPhoto(0));
    const px = try gal.loadSelectedPhoto();
    try std.testing.expectEqual(@as(u16, 16), px.width);
    try std.testing.expectEqual(@as(u16, 12), px.height);
    try std.testing.expectEqual(@as(usize, 192), px.pixels.len);
    try std.testing.expectEqual(@as(u8, 0x7C), px.pixels[0]);
    try std.testing.expect(gal.viewerPixels() != null);

    // Deleting photo 0 clears the deleted viewer entry and updates free_kb.
    try std.testing.expect(gal.requestDeleteSelected());
    _ = try gal.confirmDeleteSelected();
    try std.testing.expect(gal.viewerPixels() == null);
    try std.testing.expectEqual(@as(u32, 12_345), gal.storage.free_kb);
    try std.testing.expectEqual(@as(usize, 1), gal.count);

    // Detached SD card surfaces SdNotMounted on both load and delete.
    gal.storage.sd_mounted = false;
    try std.testing.expectError(error.SdNotMounted, gal.loadSelectedPhoto());
    try std.testing.expect(gal.requestDeleteSelected());
    try std.testing.expectError(error.SdNotMounted, gal.confirmDeleteSelected());
    try std.testing.expectEqual(@as(usize, 1), gal.count);

    // Hook I/O error surfaces LoadFailed / DeleteFailed honestly.
    gal.storage.sd_mounted = true;
    loader.fail_err = error.NotFound;
    try std.testing.expectError(error.LoadFailed, gal.loadSelectedPhoto());
    try std.testing.expect(gal.viewer_load_failed);
    del_state.fail_err = error.IoFailed;
    try std.testing.expect(gal.requestDeleteSelected());
    try std.testing.expectError(error.DeleteFailed, gal.confirmDeleteSelected());
    try std.testing.expectEqual(@as(usize, 1), gal.count);
}

test "camera gallery fault injection: unmounted SD, storage full, gallery full, delete guards, and u32 bounds" {
    var gal = Gallery.init();
    var del_state = TestDeleteState{ .free_kb = std.math.maxInt(u32) };
    gal.attachCaptureSink(.{ .write_fn = testCaptureSinkWrite });
    gal.attachPhotoDelete(.{ .ctx = @ptrCast(&del_state), .delete_photo_fn = TestDeleteState.deleteFn });
    // Empty gallery operations stay safe.
    try std.testing.expect(gal.current() == null);
    gal.nextPhoto();
    gal.prevPhoto();
    try std.testing.expect(!gal.requestDeleteSelected());
    try std.testing.expectError(error.NotPending, gal.confirmDeleteSelected());

    // Unmounted SD and StorageFull boundaries (including 2048 < 2200 full-res JPEG).
    gal.storage.sd_mounted = false;
    try std.testing.expectError(error.SdNotMounted, gal.saveCapture(.binned_1536x864, 0, false, 1));
    gal.storage.sd_mounted = true;
    gal.storage.free_kb = min_free_kb_for_capture - 1;
    try std.testing.expectError(error.StorageFull, gal.saveCapture(.binned_1536x864, 0, false, 1));
    gal.storage.free_kb = min_free_kb_for_capture;
    try std.testing.expectError(error.StorageFull, gal.saveCapture(.full_4608x2592, 0, false, 1));

    // Photo ID wrap at maxInt(u32) and free_kb update on delete.
    gal.storage.free_kb = std.math.maxInt(u32);
    gal.next_photo_id = std.math.maxInt(u32);
    const saved = try gal.saveCapture(.binned_1536x864, 0, false, 10);
    try std.testing.expectEqual(std.math.maxInt(u32), saved.id);
    try std.testing.expectEqual(@as(u32, 1), gal.next_photo_id);
    gal.storage.free_kb = std.math.maxInt(u32) - 10;
    try std.testing.expectError(error.NotPending, gal.confirmDeleteSelected());
    try std.testing.expect(gal.requestDeleteSelected());
    _ = try gal.confirmDeleteSelected();
    try std.testing.expectEqual(std.math.maxInt(u32), gal.storage.free_kb);
    try std.testing.expectEqual(@as(usize, 0), gal.count);

    // Fill gallery to max_photos and verify GalleryFull.
    gal.storage.free_kb = 512_000;
    for (0..max_photos) |i| {
        _ = try gal.saveCapture(.binned_1536x864, 0, false, @intCast(i));
    }
    try std.testing.expectError(error.GalleryFull, gal.saveCapture(.binned_1536x864, 0, false, 999));
}

test "RA8FW-2442: gallery records true encoded JPEG dimensions and mono filter returned by capture sink" {
    const Sink = struct {
        seen_filter: sensor.MonoFilter = .standard,
        seen_ev: i8 = 0,

        fn write(raw: ?*anyopaque, req: CaptureRequest) CaptureError!u32 {
            const self: *@This() = @ptrCast(@alignCast(raw orelse return error.CaptureUnavailable));
            self.seen_filter = req.mono_filter;
            self.seen_ev = req.ev_thirds;
            if (req.out_actual_width) |w| w.* = 224;
            if (req.out_actual_height) |h| h.* = 224;
            return 18;
        }
    };
    var sink = Sink{};
    var gal = Gallery.init();
    gal.storage = .{ .sd_mounted = true, .free_kb = 64_000 };
    gal.attachCaptureSink(.{ .ctx = @ptrCast(&sink), .write_fn = Sink.write });

    const entry = try gal.saveCaptureWithFilter(.full_4608x2592, 3, .red, true, 1234);
    try std.testing.expectEqual(@as(u16, 224), entry.width);
    try std.testing.expectEqual(@as(u16, 224), entry.height);
    try std.testing.expectEqual(sensor.MonoFilter.red, entry.mono_filter);
    try std.testing.expectEqual(sensor.MonoFilter.red, sink.seen_filter);
    try std.testing.expectEqual(@as(i8, 3), sink.seen_ev);
}
