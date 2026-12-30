//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared PageViewport, packed gray4 zoom/pan blitter (for .RBOOK pages),
//! and PDF crop_box zoomed-viewport transform for lossless vector PDF zoom.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_pdf = @import("fw_pdf");
const reader_mod = @import("reader.zig");
const stream_book_mod = @import("stream_book.zig");

/// Unified viewport parameters threaded into image, PDF, DjVu, and .RBOOK renderers.
pub const PageViewport = struct {
    zoom: reader_mod.ZoomState = .{},
    scroll_y_px: u64 = 0,
    longstrip: bool = false,
};

/// Blits a packed `gray4` source buffer (`src_w x src_h`) into `rect` on `surf`
/// applying `zoom.scale_pct` (100..400%) and `zoom.pan_x` / `zoom.pan_y`.
pub noinline fn zoomBlitGray4(
    src_gray4: []const u8,
    src_w: u16,
    src_h: u16,
    zoom: reader_mod.ZoomState,
    surf: *ui_gfx.Surface,
    rect: ui_gfx.Rect,
) bool {
    if (src_w == 0 or src_h == 0 or rect.w == 0 or rect.h == 0) return false;
    const src_stride: usize = (@as(usize, src_w) + 1) / 2;
    if (src_gray4.len < src_stride * @as(usize, src_h)) return false;

    const cl = rect.clamp(surf.width(), surf.height());
    if (cl.isEmpty()) return false;

    const scale_pct: u32 = std.math.clamp(@as(u32, zoom.scale_pct), reader_mod.min_zoom_pct, reader_mod.max_zoom_pct);
    const sw_fp: u64 = @as(u64, src_w) << 16;
    const sh_fp: u64 = @as(u64, src_h) << 16;
    var sx0_fp: u64 = 0;
    var sy0_fp: u64 = 0;
    var vis_w_fp: u64 = sw_fp;
    var vis_h_fp: u64 = sh_fp;

    if (scale_pct > 100) {
        vis_w_fp = @max((sw_fp * 100) / scale_pct, 1 << 16);
        vis_h_fp = @max((sh_fp * 100) / scale_pct, 1 << 16);
        const max_pan_x: u64 = @max((@as(u64, cl.w) * scale_pct) / 100, cl.w) - cl.w;
        const max_pan_y: u64 = @max((@as(u64, cl.h) * scale_pct) / 100, cl.h) - cl.h;
        const px: u64 = @min(@as(u64, @intCast(@max(zoom.pan_x, 0))), max_pan_x);
        const py: u64 = @min(@as(u64, @intCast(@max(zoom.pan_y, 0))), max_pan_y);
        if (max_pan_x > 0) sx0_fp = ((sw_fp - vis_w_fp) * px) / max_pan_x;
        if (max_pan_y > 0) sy0_fp = ((sh_fp - vis_h_fp) * py) / max_pan_y;
    }

    const step_x_fp: u64 = @max(vis_w_fp / cl.w, 1);
    const step_y_fp: u64 = @max(vis_h_fp / cl.h, 1);

    if (surf.format == .gray4 and surf.pixels != null) {
        const fb = surf.pixels.?;
        const gx0: usize = @as(usize, surf.clip.x) + cl.x;
        const gy0: usize = @as(usize, surf.clip.y) + cl.y;
        const max_w: usize = if (gx0 < surf.fb_w) @min(@as(usize, cl.w), surf.fb_w - gx0) else 0;
        const max_h: usize = if (gy0 < surf.fb_h) @min(@as(usize, cl.h), surf.fb_h - gy0) else 0;
        for (0..max_h) |dy| {
            const sy: usize = @min(@as(usize, @intCast((sy0_fp + @as(u64, dy) * step_y_fp) >> 16)), @as(usize, src_h) - 1);
            const src_row = src_gray4[sy * src_stride ..];
            const dst_row = fb[(gy0 + dy) * surf.stride_bytes ..];
            for (0..max_w) |dx| {
                const sx: usize = @min(@as(usize, @intCast((sx0_fp + @as(u64, dx) * step_x_fp) >> 16)), @as(usize, src_w) - 1);
                const sb = src_row[sx >> 1];
                const g4: u8 = if ((sx & 1) == 0) (sb >> 4) else (sb & 0x0F);
                const gx = gx0 + dx;
                const bi = gx >> 1;
                dst_row[bi] = if ((gx & 1) == 0) (dst_row[bi] & 0x0F) | (g4 << 4) else (dst_row[bi] & 0xF0) | g4;
            }
        }
        surf.markDirtyLocal(cl);
        return true;
    }

    for (0..cl.h) |dy_u| {
        const dy: u16 = @intCast(dy_u);
        const sy: usize = @min(@as(usize, @intCast((sy0_fp + @as(u64, dy_u) * step_y_fp) >> 16)), @as(usize, src_h) - 1);
        const src_row = src_gray4[sy * src_stride ..];
        for (0..cl.w) |dx_u| {
            const dx: u16 = @intCast(dx_u);
            const sx: usize = @min(@as(usize, @intCast((sx0_fp + @as(u64, dx_u) * step_x_fp) >> 16)), @as(usize, src_w) - 1);
            const sb = src_row[sx >> 1];
            const g4: u4 = if ((sx & 1) == 0) @truncate(sb >> 4) else @truncate(sb & 0x0F);
            surf.setPixelUncheckedDirty(cl.x +| dx, cl.y +| dy, ui_gfx.Color.fromGray4(g4));
        }
    }
    surf.markDirtyLocal(cl);
    return true;
}

/// Renders an `.RBOOK` page through `rbook_hook`, applying real zoom/pan when `zoom.isZoomed()`.
pub noinline fn renderRbookWithZoom(
    rh: stream_book_mod.RbookHostHook,
    page_idx: u32,
    zoom: reader_mod.ZoomState,
    scratch_buf: ?[]u8,
    surf: *ui_gfx.Surface,
    rect: ui_gfx.Rect,
) bool {
    if (!zoom.isZoomed()) {
        return rh.render_page_fn(rh.ctx, page_idx, surf, rect);
    }
    const cl = rect.clamp(surf.width(), surf.height());
    if (cl.isEmpty()) return false;
    const needed = ui_gfx.Surface.bytesPerRow(cl.w, .gray4) * @as(usize, cl.h);

    if (scratch_buf) |sb| {
        if (sb.len >= needed) {
            const buf = sb[0..needed];
            @memset(buf, 0xFF);
            var tmp = ui_gfx.Surface.init(cl.w, cl.h, buf, .gray4);
            if (!rh.render_page_fn(rh.ctx, page_idx, &tmp, tmp.bounds())) return false;
            return zoomBlitGray4(buf, cl.w, cl.h, zoom, surf, cl);
        }
    }
    var small_buf: [4096]u8 = undefined;
    if (needed <= small_buf.len) {
        const buf = small_buf[0..needed];
        @memset(buf, 0xFF);
        var tmp = ui_gfx.Surface.init(cl.w, cl.h, buf, .gray4);
        if (!rh.render_page_fn(rh.ctx, page_idx, &tmp, tmp.bounds())) return false;
        return zoomBlitGray4(buf, cl.w, cl.h, zoom, surf, cl);
    }
    return rh.render_page_fn(rh.ctx, page_idx, surf, rect);
}

/// Maps a zoomed/panned screen viewport back into PDF `crop_box` user coordinates so
/// `fw_pdf.renderPageBand` re-rasterizes vector paths and text at full zoomed scale.
pub fn computePdfZoomedCropBox(
    crop_box: fw_pdf.Rect,
    rotate: i32,
    zoom: reader_mod.ZoomState,
    dst_w: u16,
    dst_h: u16,
) fw_pdf.Rect {
    if (!zoom.isZoomed() or dst_w == 0 or dst_h == 0) return crop_box;
    const bw = crop_box.x1 - crop_box.x0;
    const bh = crop_box.y1 - crop_box.y0;
    if (bw <= 0 or bh <= 0) return crop_box;

    const scale_pct: u32 = std.math.clamp(@as(u32, zoom.scale_pct), reader_mod.min_zoom_pct, reader_mod.max_zoom_pct);
    const inv_scale: f32 = 100.0 / @as(f32, @floatFromInt(scale_pct));
    const max_pan_x: u64 = @max((@as(u64, dst_w) * scale_pct) / 100, dst_w) - dst_w;
    const max_pan_y: u64 = @max((@as(u64, dst_h) * scale_pct) / 100, dst_h) - dst_h;
    const px: u64 = @min(@as(u64, @intCast(@max(zoom.pan_x, 0))), max_pan_x);
    const py: u64 = @min(@as(u64, @intCast(@max(zoom.pan_y, 0))), max_pan_y);

    const fu0: f32 = if (max_pan_x > 0) (1.0 - inv_scale) * (@as(f32, @floatFromInt(px)) / @as(f32, @floatFromInt(max_pan_x))) else 0.0;
    const fv0: f32 = if (max_pan_y > 0) (1.0 - inv_scale) * (@as(f32, @floatFromInt(py)) / @as(f32, @floatFromInt(max_pan_y))) else 0.0;
    const fu1: f32 = @min(fu0 + inv_scale, 1.0);
    const fv1: f32 = @min(fv0 + inv_scale, 1.0);

    const norm_rot = @mod(rotate, 360);
    return switch (norm_rot) {
        90 => .{
            .x0 = crop_box.x0 + fv0 * bw,
            .x1 = crop_box.x0 + fv1 * bw,
            .y0 = crop_box.y0 + fu0 * bh,
            .y1 = crop_box.y0 + fu1 * bh,
        },
        180 => .{
            .x0 = crop_box.x1 - fu1 * bw,
            .x1 = crop_box.x1 - fu0 * bw,
            .y0 = crop_box.y0 + fv0 * bh,
            .y1 = crop_box.y0 + fv1 * bh,
        },
        270 => .{
            .x0 = crop_box.x1 - fv1 * bw,
            .x1 = crop_box.x1 - fv0 * bw,
            .y0 = crop_box.y1 - fu1 * bh,
            .y1 = crop_box.y1 - fu0 * bh,
        },
        else => .{
            .x0 = crop_box.x0 + fu0 * bw,
            .x1 = crop_box.x0 + fu1 * bw,
            .y0 = crop_box.y1 - fv1 * bh,
            .y1 = crop_box.y1 - fv0 * bh,
        },
    };
}

/// Computes a stable 64-bit hash of zoom state for page-cache keys.
pub fn zoomCacheTag(zoom: reader_mod.ZoomState) u64 {
    const s: u64 = zoom.scale_pct;
    const px: u64 = @bitCast(@as(i64, zoom.pan_x));
    const py: u64 = @bitCast(@as(i64, zoom.pan_y));
    return (s *% 0x9E37_79B9_7F4A_7C15) ^ std.math.rotl(u64, px, 17) ^ std.math.rotl(u64, py, 41);
}

test "zoomBlitGray4 magnifies and pans quadrants accurately" {
    var src_buf: [16 * 8]u8 = @splat(0xFF);
    var src_surf = ui_gfx.Surface.init(16, 16, &src_buf, .gray4);
    src_surf.fillRect(ui_gfx.Rect.init(0, 0, 8, 8), ui_gfx.Color.fromGray4(0));
    src_surf.fillRect(ui_gfx.Rect.init(8, 0, 8, 8), ui_gfx.Color.fromGray4(4));
    src_surf.fillRect(ui_gfx.Rect.init(0, 8, 8, 8), ui_gfx.Color.fromGray4(8));
    src_surf.fillRect(ui_gfx.Rect.init(8, 8, 8, 8), ui_gfx.Color.fromGray4(15));

    var dst_buf: [16 * 8]u8 = @splat(0xFF);
    var dst_surf = ui_gfx.Surface.init(16, 16, &dst_buf, .gray4);

    var z_tl = reader_mod.ZoomState{};
    z_tl.setScale(200, 16, 16);
    try std.testing.expect(zoomBlitGray4(&src_buf, 16, 16, z_tl, &dst_surf, dst_surf.bounds()));
    try std.testing.expectEqual(@as(u4, 0), dst_surf.getPixel(12, 12).toGray4());

    var z_br = z_tl;
    z_br.pan(16, 16, 16, 16);
    try std.testing.expect(zoomBlitGray4(&src_buf, 16, 16, z_br, &dst_surf, dst_surf.bounds()));
    try std.testing.expectEqual(@as(u4, 15), dst_surf.getPixel(2, 2).toGray4());

    var z_tr = z_tl;
    z_tr.pan(16, 0, 16, 16);
    try std.testing.expect(zoomBlitGray4(&src_buf, 16, 16, z_tr, &dst_surf, dst_surf.bounds()));
    try std.testing.expectEqual(@as(u4, 4), dst_surf.getPixel(2, 2).toGray4());
}

test "computePdfZoomedCropBox maps zoomed top-left and bottom-right into PDF user space" {
    const media = fw_pdf.Rect{ .x0 = 0, .y0 = 0, .x1 = 600, .y1 = 800 };
    var z = reader_mod.ZoomState{};
    z.setScale(200, 100, 100);
    const tl = computePdfZoomedCropBox(media, 0, z, 100, 100);
    try std.testing.expectApproxEqAbs(@as(f32, 0), tl.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 300), tl.x1, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 400), tl.y0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 800), tl.y1, 0.5);

    z.pan(100, 100, 100, 100);
    const br = computePdfZoomedCropBox(media, 0, z, 100, 100);
    try std.testing.expectApproxEqAbs(@as(f32, 300), br.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 600), br.x1, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), br.y0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 400), br.y1, 0.5);
}
