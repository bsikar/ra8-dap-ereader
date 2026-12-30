//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Webtoon / Long-Strip virtual vertical layout and seamless
//! multi-slice viewport compositor (0 px inter-slice seam gap, full-bleed
//! fit-width scaling, true cumulative variable-height math, and honest
//! scroll-based progress calculation).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const cbz_mod = @import("cbz_adapter.zig");
const decoder = @import("cbz_decoder.zig");
const scaler = @import("img_stream_scaler.zig");
const reader_mod = @import("reader.zig");

pub const SliceLocation = struct {
    slice_idx: usize = 0,
    slice_y_start: u64 = 0,
    slice_height: u32 = 0,
    offset_y: u32 = 0,
};

pub const VirtualStripLayout = struct {
    /// Scaled fit-width height in pixels of slice `idx` for a viewport of width `viewport_w`.
    pub fn sliceScaledHeight(
        cbz: *const cbz_mod.CbzAdapter,
        idx: usize,
        viewport_w: u16,
        fallback_h: u16,
    ) u32 {
        if (idx >= cbz.page_count or viewport_w == 0) return @max(@as(u32, fallback_h), 1);
        const pg = cbz.pages[idx];
        const ph = pg.fullHeightPx();
        if (pg.width_px > 0 and ph > 0) {
            const num: u64 = @as(u64, ph) * @as(u64, viewport_w) + (@as(u64, pg.width_px) / 2);
            const h: u64 = @max(num / @as(u64, pg.width_px), 1);
            return @intCast(@min(h, std.math.maxInt(u32)));
        }
        return @max(@as(u32, fallback_h), 1);
    }

    /// True cumulative height (sum of all per-slice fit-width scaled heights).
    pub fn totalHeightPx(cbz: *const cbz_mod.CbzAdapter, viewport_w: u16, fallback_h: u16) u64 {
        var total: u64 = 0;
        for (0..cbz.page_count) |i| {
            total +|= sliceScaledHeight(cbz, i, viewport_w, fallback_h);
        }
        return total;
    }

    /// Maximum reachable global scroll offset: `total_h -| viewport_h`.
    pub fn maxGlobalScroll(total_h: u64, viewport_h: u16) u64 {
        return total_h -| @as(u64, viewport_h);
    }

    /// Honest reading progress permille (0..1000) computed from `global_y + viewport_h`.
    /// At `global_y = 0` on a multi-screen strip, reports `< 1000` (not 100%).
    pub fn progressPermille(global_y: u64, total_h: u64, viewport_h: u16) u16 {
        if (total_h == 0) return 0;
        const vh: u64 = @max(@as(u64, viewport_h), 1);
        if (total_h <= vh) return 1000;
        const bottom = @min(global_y +| vh, total_h);
        return @intCast(@min((bottom * 1000) / total_h, 1000));
    }

    /// Maps a global Y pixel offset into the owning slice and local Y offset.
    pub fn locateGlobalY(
        cbz: *const cbz_mod.CbzAdapter,
        global_y: u64,
        viewport_w: u16,
        fallback_h: u16,
    ) SliceLocation {
        if (cbz.page_count == 0) return .{};
        var acc: u64 = 0;
        for (0..cbz.page_count) |i| {
            const sh = sliceScaledHeight(cbz, i, viewport_w, fallback_h);
            if (global_y < acc + sh or i + 1 == cbz.page_count) {
                const off = if (global_y > acc) @min(global_y - acc, sh -| 1) else 0;
                return .{
                    .slice_idx = i,
                    .slice_y_start = acc,
                    .slice_height = sh,
                    .offset_y = @intCast(off),
                };
            }
            acc +|= sh;
        }
        return .{};
    }

    /// Computes global Y pixel offset from a `(slice_idx, offset_y)` pair.
    pub fn globalYFor(
        cbz: *const cbz_mod.CbzAdapter,
        slice_idx: usize,
        offset_y: u32,
        viewport_w: u16,
        fallback_h: u16,
    ) u64 {
        const limit = @min(slice_idx, cbz.page_count);
        var acc: u64 = 0;
        for (0..limit) |i| {
            acc +|= sliceScaledHeight(cbz, i, viewport_w, fallback_h);
        }
        return acc +| offset_y;
    }
};

/// Composites a full-bleed vertical long-strip viewport starting at `global_y`,
/// seamlessly stitching across slice boundaries with 0 px seam gaps and optional zoom/pan.
pub fn compositeLongstripViewport(
    cbz: *cbz_mod.CbzAdapter,
    hook: decoder.CbzPageLoaderHook,
    global_y: u64,
    zoom: reader_mod.ZoomState,
    surf: *ui_gfx.Surface,
    rect: ui_gfx.Rect,
    io_scratch: []u8,
    gray8_scratch: []u8,
    decode_scratch: []u8,
    dither: decoder.DitherMode,
) bool {
    return compositeLongstripViewportWithErr(cbz, hook, global_y, zoom, surf, rect, io_scratch, gray8_scratch, decode_scratch, dither, null);
}

pub noinline fn compositeLongstripViewportWithErr(
    cbz: *cbz_mod.CbzAdapter,
    hook: decoder.CbzPageLoaderHook,
    global_y: u64,
    zoom: reader_mod.ZoomState,
    surf: *ui_gfx.Surface,
    rect: ui_gfx.Rect,
    io_scratch: []u8,
    gray8_scratch: []u8,
    decode_scratch: []u8,
    dither: decoder.DitherMode,
    last_err: ?*?decoder.DecodeError,
) bool {
    const cl = rect.clamp(surf.width(), surf.height());
    if (cl.isEmpty() or cbz.page_count == 0) return false;

    const scale_pct: u32 = std.math.clamp(@as(u32, zoom.scale_pct), reader_mod.min_zoom_pct, reader_mod.max_zoom_pct);
    const effective_w: u16 = @intCast(@min(@max((@as(u32, cl.w) * scale_pct) / 100, cl.w), std.math.maxInt(u16)));
    const pan_x: u32 = @min(@as(u32, @intCast(@max(zoom.pan_x, 0))), effective_w -| cl.w);

    const view_top: u64 = global_y;
    const view_bot: u64 = view_top + @as(u64, cl.h);
    var drew_any = false;
    var filled_until_y: u16 = 0;

    var cur_y: u64 = 0;
    var idx: usize = 0;
    while (idx < cbz.page_count and cur_y < view_bot) : (idx += 1) {
        const pg = &cbz.pages[idx];
        var sh = VirtualStripLayout.sliceScaledHeight(cbz, idx, effective_w, cl.h);
        if (cur_y + sh <= view_top) {
            cur_y +|= sh;
            continue;
        }

        const raw = hook.loadPage(pg.archive_offset, pg.compressed_size, io_scratch) catch |err| {
            if (last_err) |eo| eo.* = err;
            cur_y +|= sh;
            continue;
        };
        const info = decoder.probeHeader(raw) catch |err| {
            if (last_err) |eo| eo.* = err;
            cur_y +|= sh;
            continue;
        };
        const iw: u32 = info.widthPx();
        const ih: u32 = info.heightPx();
        if (pg.width_px == 0 or pg.fullHeightPx() == 0) {
            cbz.setPageDims32(idx, iw, ih);
            sh = VirtualStripLayout.sliceScaledHeight(cbz, idx, effective_w, cl.h);
        }
        if (cur_y + sh <= view_top) {
            cur_y +|= sh;
            continue;
        }

        const vis_top: u64 = @max(cur_y, view_top);
        const vis_bot: u64 = @min(cur_y + sh, view_bot);
        if (vis_bot > vis_top) {
            const dst_rel_y: u16 = @intCast(vis_top - view_top);
            const dst_band_h: u16 = @intCast(vis_bot - vis_top);
            const slice_off_y: u64 = vis_top - cur_y;

            const ew32: u32 = @max(@as(u32, effective_w), 1);
            const sh32: u32 = @max(sh, 1);
            const sy_off32: u32 = @intCast(@min(slice_off_y, std.math.maxInt(u32)));
            const src_x0: u32 = @min(scaler.mulDiv32(pan_x, iw, ew32), iw -| 1);
            const src_x1: u32 = @min(scaler.mulDiv32(pan_x + cl.w, iw, ew32) + 1, iw);
            const crop_w: u32 = @max(src_x1 -| src_x0, 1);

            const src_y0: u32 = @min(scaler.mulDiv32(sy_off32, ih, sh32), ih -| 1);
            const src_y1: u32 = @min(scaler.mulDiv32(sy_off32 + dst_band_h, ih, sh32) + 1, ih);
            const crop_h: u32 = @max(src_y1 -| src_y0, 1);

            const dst_band = ui_gfx.Rect.init(cl.x, cl.y +| dst_rel_y, cl.w, dst_band_h);
            _ = decoder.decodeImageToGray4(raw, surf, dst_band, gray8_scratch, decode_scratch, .{
                .crop32 = .{ .x = src_x0, .y = src_y0, .w = crop_w, .h = crop_h },
                .dither = dither,
                .scale_mode = .stretch,
                .bg_gray4 = 15,
            }) catch |err| {
                if (last_err) |eo| eo.* = err;
                cur_y +|= sh;
                continue;
            };
            drew_any = true;
            filled_until_y = @max(filled_until_y, dst_rel_y +| dst_band_h);
        }
        cur_y +|= sh;
    }

    if (drew_any and filled_until_y < cl.h) {
        surf.fillRect(ui_gfx.Rect.init(cl.x, cl.y +| filled_until_y, cl.w, cl.h -| filled_until_y), ui_gfx.Color.white);
    }
    return drew_any;
}

test "VirtualStripLayout variable heights, maxGlobalScroll, and honest scroll progress" {
    var cbz = cbz_mod.CbzAdapter.init(false);
    try cbz.addPage("s0.pgm", 0, 10, 100, 200);
    try cbz.addPage("s1.pgm", 10, 10, 100, 300);
    const total = VirtualStripLayout.totalHeightPx(&cbz, 200, 200);
    try std.testing.expectEqual(@as(u64, 1000), total);
    try std.testing.expectEqual(@as(u64, 750), VirtualStripLayout.maxGlobalScroll(total, 250));

    try std.testing.expectEqual(@as(u16, 250), VirtualStripLayout.progressPermille(0, total, 250));
    try std.testing.expectEqual(@as(u16, 600), VirtualStripLayout.progressPermille(350, total, 250));
    try std.testing.expectEqual(@as(u16, 1000), VirtualStripLayout.progressPermille(750, total, 250));

    const loc = VirtualStripLayout.locateGlobalY(&cbz, 450, 200, 200);
    try std.testing.expectEqual(@as(usize, 1), loc.slice_idx);
    try std.testing.expectEqual(@as(u32, 50), loc.offset_y);
}

test "compositeLongstripViewport stitches two slices seamlessly across boundary with 0 px seam" {
    const MockStrip = struct {
        const s0 = "P5\n4 4\n255\n\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
        const s1 = "P5\n4 4\n255\n\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF";
        fn read(_: ?*anyopaque, off: u64, _: u32, dst: []u8) decoder.DecodeError![]const u8 {
            const src = if (off == 0) s0 else s1;
            @memcpy(dst[0..src.len], src);
            return dst[0..src.len];
        }
    };
    var cbz = cbz_mod.CbzAdapter.init(false);
    try cbz.addPage("0.pgm", 0, MockStrip.s0.len, 4, 4);
    try cbz.addPage("1.pgm", 100, MockStrip.s1.len, 4, 4);

    var fb: [8 * 4]u8 = @splat(0x88);
    var surf = ui_gfx.Surface.init(8, 8, &fb, .gray4);
    var io: [64]u8 = undefined;
    var g8: [64]u8 = undefined;
    const hook = decoder.CbzPageLoaderHook{ .ctx = null, .read_entry = MockStrip.read };

    try std.testing.expect(compositeLongstripViewport(&cbz, hook, 4, .{}, &surf, surf.bounds(), &io, &g8, &.{}, .nearest));
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(4, 3).toGray4());
    try std.testing.expectEqual(@as(u4, 15), surf.getPixel(4, 4).toGray4());
}
