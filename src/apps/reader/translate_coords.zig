//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Viewport-aware coordinate mapping, viewport culling, and `fw_translate.overlay`
//! + `overlay_mask` rendering adapter for manga/webtoon translation overlays.
//! Transforms raw image-space bubble coordinates through letterbox page bounds,
//! dual-spread halves, longstrip `scroll_y_px`, and `ZoomViewport` scale/pan,
//! and ensures peeking (`show_original == true`) skips painting any opaque mask
//! so the underlying manga artwork stays completely unobstructed.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_translate = @import("fw_translate");
const overlay = @import("translate_overlay.zig");

/// Point in raw source-page image coordinates.
pub const PagePoint = struct {
    x: u16,
    y: u16,
};

/// Active page-to-screen mapping covering letterbox bounds, dual-spread half
/// rects, longstrip vertical scrolling, and pinch/zoom pan.
pub const ViewportTransform = struct {
    page_rect: ui_gfx.Rect = .{},
    source_w: u16 = 0,
    source_h: u16 = 0,
    scroll_y_px: i32 = 0,
    zoom_scale_pct: u16 = 100,
    zoom_pan_x: i32 = 0,
    zoom_pan_y: i32 = 0,
    viewport_w: u16 = 0,
    viewport_h: u16 = 0,

    pub fn isValid(self: ViewportTransform) bool {
        return self.source_w > 0 and self.source_h > 0 and
            self.page_rect.w > 0 and self.page_rect.h > 0 and
            self.viewport_w > 0 and self.viewport_h > 0 and
            self.zoom_scale_pct > 0;
    }

    pub fn identity(width: u16, height: u16) ViewportTransform {
        return .{
            .page_rect = ui_gfx.Rect.init(0, 0, width, height),
            .source_w = width,
            .source_h = height,
            .viewport_w = width,
            .viewport_h = height,
        };
    }
};

/// Maps a raw image-space bubble rect into clipped screen coordinates, or returns
/// `null` when the bubble is completely outside the visible viewport (culling).
pub fn pageToScreenRect(xform: ViewportTransform, page_box: overlay.Rect) ?ui_gfx.Rect {
    if (!xform.isValid() or page_box.w == 0 or page_box.h == 0) return null;

    const scale_num_x: i64 = @as(i64, xform.page_rect.w) * @as(i64, xform.zoom_scale_pct);
    const scale_den_x: i64 = @as(i64, xform.source_w) * 100;
    const scale_num_y: i64 = @as(i64, xform.page_rect.h) * @as(i64, xform.zoom_scale_pct);
    const scale_den_y: i64 = @as(i64, xform.source_h) * 100;

    const sx0: i64 = @as(i64, xform.page_rect.x) + @divFloor(@as(i64, page_box.x) * scale_num_x, scale_den_x) - @as(i64, xform.zoom_pan_x);
    const sy0: i64 = @as(i64, xform.page_rect.y) + @divFloor(@as(i64, page_box.y) * scale_num_y, scale_den_y) - @as(i64, xform.scroll_y_px) - @as(i64, xform.zoom_pan_y);
    const sx1: i64 = @as(i64, xform.page_rect.x) + @divFloor(@as(i64, @as(u32, page_box.x) + page_box.w) * scale_num_x, scale_den_x) - @as(i64, xform.zoom_pan_x);
    const sy1: i64 = @as(i64, xform.page_rect.y) + @divFloor(@as(i64, @as(u32, page_box.y) + page_box.h) * scale_num_y, scale_den_y) - @as(i64, xform.scroll_y_px) - @as(i64, xform.zoom_pan_y);

    const vw: i64 = xform.viewport_w;
    const vh: i64 = xform.viewport_h;
    if (sx1 <= 0 or sy1 <= 0 or sx0 >= vw or sy0 >= vh) return null;

    const cx0: i64 = @max(@as(i64, 0), sx0);
    const cy0: i64 = @max(@as(i64, 0), sy0);
    const cx1: i64 = @min(vw, sx1);
    const cy1: i64 = @min(vh, sy1);
    if (cx1 <= cx0 or cy1 <= cy0) return null;

    return ui_gfx.Rect.init(
        @intCast(cx0),
        @intCast(cy0),
        @intCast(cx1 - cx0),
        @intCast(cy1 - cy0),
    );
}

/// Inverse-maps a screen tap coordinate `(screen_x, screen_y)` back to raw image-space
/// page coordinates, or returns `null` if outside the source page bounds.
pub fn screenToPagePoint(xform: ViewportTransform, screen_x: u16, screen_y: u16) ?PagePoint {
    if (!xform.isValid()) return null;
    if (screen_x >= xform.viewport_w or screen_y >= xform.viewport_h) return null;

    const rel_x: i64 = @as(i64, screen_x) - @as(i64, xform.page_rect.x) + @as(i64, xform.zoom_pan_x);
    const rel_y: i64 = @as(i64, screen_y) - @as(i64, xform.page_rect.y) + @as(i64, xform.scroll_y_px) + @as(i64, xform.zoom_pan_y);
    if (rel_x < 0 or rel_y < 0) return null;

    const scale_num_x: i64 = @as(i64, xform.page_rect.w) * @as(i64, xform.zoom_scale_pct);
    const scale_den_x: i64 = @as(i64, xform.source_w) * 100;
    const scale_num_y: i64 = @as(i64, xform.page_rect.h) * @as(i64, xform.zoom_scale_pct);
    const scale_den_y: i64 = @as(i64, xform.source_h) * 100;
    if (scale_num_x <= 0 or scale_num_y <= 0) return null;

    const px: i64 = @divFloor(rel_x * scale_den_x, scale_num_x);
    const py: i64 = @divFloor(rel_y * scale_den_y, scale_num_y);
    if (px < 0 or py < 0 or px >= xform.source_w or py >= xform.source_h) return null;

    return .{
        .x = @intCast(px),
        .y = @intCast(py),
    };
}

/// Collects indices of bubbles that intersect the active viewport, culling off-screen
/// bubbles (e.g. tall vertical webtoon strips).
pub fn collectVisibleBubbles(
    bubbles: []const overlay.TranslatedBubble,
    xform: ViewportTransform,
    out_indices: []usize,
) usize {
    var count: usize = 0;
    for (bubbles, 0..) |b, idx| {
        if (count >= out_indices.len) break;
        if (pageToScreenRect(xform, b.box) != null) {
            out_indices[count] = idx;
            count += 1;
        }
    }
    return count;
}

/// Maps a `fw_translate.overlay.TextSize` ladder rung to a `ui_gfx` pixel font height.
pub fn textSizeToPx(size: fw_translate.overlay.TextSize) u8 {
    return switch (size) {
        .clock_120 => 48,
        .title_68 => 42,
        .size_5 => 34,
        .size_4 => 28,
        .size_3 => 24,
        .body_38 => 24,
        .size_2 => 20,
        .size_1 => 18,
        .ui_30 => 16,
        .ui_26, .default => 14,
        .ui_20 => 12,
        .ui_16 => 10,
    };
}

fn colorFromRgb24(rgb: u32) ui_gfx.Color {
    return ui_gfx.Color.fromRgb(
        @intCast((rgb >> 16) & 0xFF),
        @intCast((rgb >> 8) & 0xFF),
        @intCast(rgb & 0xFF),
    );
}

/// Concrete `fw_translate.overlay.Paint` adapter rendering directly into a `ui_gfx.RenderCtx`.
pub const UiGfxOverlayPaint = struct {
    ctx: ui_gfx.RenderCtx,
    fill_ops: u32 = 0,
    text_ops: u32 = 0,

    pub fn paint(self: *UiGfxOverlayPaint) fw_translate.overlay.Paint {
        return .{
            .ctx = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    const vtable = fw_translate.overlay.Paint.VTable{
        .fill_rect = fillRectCb,
        .draw_text = drawTextCb,
        .text_size = textSizeCb,
        .draw_text_style = drawTextStyleCb,
        .text_size_style = textSizeStyleCb,
    };

    fn fillRectCb(raw: *anyopaque, x: i32, y: i32, w: i32, h: i32, color: u32) void {
        const self: *UiGfxOverlayPaint = @ptrCast(@alignCast(raw));
        if (w <= 0 or h <= 0) return;
        const sw: i32 = self.ctx.surf.width();
        const sh: i32 = self.ctx.surf.height();
        const x0: i32 = @max(x, 0);
        const y0: i32 = @max(y, 0);
        const x1: i32 = @min(x + w, sw);
        const y1: i32 = @min(y + h, sh);
        if (x1 <= x0 or y1 <= y0) return;
        self.ctx.surf.fillRect(
            ui_gfx.Rect.init(@intCast(x0), @intCast(y0), @intCast(x1 - x0), @intCast(y1 - y0)),
            colorFromRgb24(color),
        );
        self.fill_ops += 1;
    }

    fn textSizeCb(raw: *anyopaque, str: []const u8) fw_translate.overlay.TextExtent {
        return textSizeStyleCb(raw, str, .sans, .regular, .ui_26);
    }

    fn textSizeStyleCb(
        _: *anyopaque,
        str: []const u8,
        _: fw_translate.overlay.Face,
        weight: fw_translate.overlay.Weight,
        size: fw_translate.overlay.TextSize,
    ) fw_translate.overlay.TextExtent {
        const px = textSizeToPx(size);
        return .{
            .w = ui_gfx.measureTextPx(px, weight == .bold, str),
            .h = ui_gfx.lineHeightPx(px),
        };
    }

    fn drawTextCb(raw: *anyopaque, x: i32, y: i32, str: []const u8, fg: u32, bg: u32) void {
        drawTextStyleCb(raw, x, y, str, .sans, .regular, .ui_26, fg, bg);
    }

    fn drawTextStyleCb(
        raw: *anyopaque,
        x: i32,
        y: i32,
        str: []const u8,
        _: fw_translate.overlay.Face,
        weight: fw_translate.overlay.Weight,
        size: fw_translate.overlay.TextSize,
        fg: u32,
        bg: u32,
    ) void {
        const self: *UiGfxOverlayPaint = @ptrCast(@alignCast(raw));
        if (x < 0 or y < 0) return;
        const px = textSizeToPx(size);
        ui_gfx.drawTextPx(
            self.ctx.surf,
            px,
            weight == .bold,
            x,
            y,
            str,
            colorFromRgb24(fg),
            colorFromRgb24(bg),
        );
        self.text_ops += 1;
    }
};

pub const OverlayRenderStats = struct {
    bubbles_drawn: usize = 0,
    bubbles_peeked: usize = 0,
    bubbles_culled: usize = 0,
    sfx_skipped: usize = 0,
    damage_count: usize = 0,
    fill_ops: u32 = 0,
    text_ops: u32 = 0,
};

fn sidecarShapeFor(shape: overlay.BubbleShape) fw_translate.sidecar.Shape {
    return switch (shape) {
        .rect => .rect,
        .rounded_rect => .rounded_rect,
        .ellipse => .ellipse,
        .cloud => .cloud,
    };
}

/// Renders ready overlay bubbles through `ViewportTransform` using `fw_translate.overlay`
/// (`fitText`, `renderBubble`, `overlay_mask`) and emits minimal partial-refresh damage rects.
///
/// When `b.show_original == true` (user tapped bubble to peek), this function SKIPS painting
/// any opaque white mask over the bubble so raw manga artwork underneath stays unobstructed.
pub fn renderOverlay(
    ov: *const overlay.TranslateOverlay,
    ctx: ui_gfx.RenderCtx,
    xform_opt: ?ViewportTransform,
    out_damage: []ui_gfx.Rect,
) OverlayRenderStats {
    var stats = OverlayRenderStats{};
    if (!ov.enabled or ov.status != .ready) return stats;

    const xform = xform_opt orelse ov.viewport_xform orelse ViewportTransform.identity(ctx.surf.width(), ctx.surf.height());
    var adapter = UiGfxOverlayPaint{ .ctx = ctx };
    const p = adapter.paint();

    const style = fw_translate.overlay.Style{
        .fg_color = fw_translate.overlay.default_fg,
        .bg_color = fw_translate.overlay.default_bg,
        .border_color = fw_translate.overlay.default_border,
        .pad = 4,
        .border_w = switch (ov.render_style) {
            .opaque_white_fill => 0,
            .bordered_callout, .translucent_badge, .caption_below, .side_by_side_card => 2,
        },
        .line_gap = 2,
        .alignment = .center,
        .face = .sans,
        .weight = .regular,
    };

    var breaks: [fw_translate.overlay.max_lines]u16 = undefined;
    for (ov.bubbles[0..ov.bubble_count]) |b| {
        if (b.is_sfx and ov.sfx_handling == .hide) {
            stats.sfx_skipped += 1;
            continue;
        }
        const screen_box = pageToScreenRect(xform, b.box) orelse {
            stats.bubbles_culled += 1;
            continue;
        };
        if (screen_box.w < 12 or screen_box.h < 12) {
            stats.bubbles_culled += 1;
            continue;
        }

        // Peek toggle MUST leave raw manga artwork completely unobstructed (zero opaque mask).
        if (!overlay.shouldPaintBubbleMask(&b)) {
            stats.bubbles_peeked += 1;
            if (b.inspect_open) {
                const tick_len: u16 = @min(@as(u16, 10), @min(screen_box.w / 3, screen_box.h / 3));
                if (tick_len >= 2) {
                    ctx.surf.fillRect(ui_gfx.Rect.init(screen_box.x, screen_box.y, tick_len, 1), ctx.theme.border_strong);
                    ctx.surf.fillRect(ui_gfx.Rect.init(screen_box.x, screen_box.y, 1, tick_len), ctx.theme.border_strong);
                }
            }
            if (stats.damage_count < out_damage.len) {
                out_damage[stats.damage_count] = screen_box;
                stats.damage_count += 1;
            }
            continue;
        }

        const draw_box: ui_gfx.Rect = switch (ov.render_style) {
            .caption_below => blk: {
                const cap_h: u16 = @min(@as(u16, 48), xform.viewport_h -| screen_box.bottom());
                if (cap_h >= 20) {
                    break :blk ui_gfx.Rect.init(screen_box.x, screen_box.bottom(), screen_box.w, cap_h);
                }
                break :blk screen_box;
            },
            .side_by_side_card => blk: {
                const right_space = xform.viewport_w -| screen_box.right();
                if (right_space >= 80) {
                    break :blk ui_gfx.Rect.init(screen_box.right(), screen_box.y, @min(screen_box.w, right_space), screen_box.h);
                }
                break :blk screen_box;
            },
            else => screen_box,
        };

        const spec = fw_translate.overlay.BubbleSpec{
            .x = draw_box.x,
            .y = draw_box.y,
            .w = draw_box.w,
            .h = draw_box.h,
            .shape = sidecarShapeFor(b.shape),
            .text_orientation = if (b.vertical_source) .vertical_rl else .horizontal,
            .corner_radius = if (b.corner_radius > 0) b.corner_radius else 6,
        };

        const txt = b.translatedText();
        const fit = fw_translate.overlay.fitText(&p, spec, style, txt, &breaks) catch continue;
        const dmg = fw_translate.overlay.renderBubble(
            &p,
            spec,
            style,
            fit.font_size_px,
            txt,
            breaks[0..fit.line_count],
        ) catch continue;

        stats.bubbles_drawn += 1;
        if (stats.damage_count < out_damage.len and dmg.w > 0 and dmg.h > 0) {
            out_damage[stats.damage_count] = ui_gfx.Rect.init(
                @intCast(@max(dmg.x, 0)),
                @intCast(@max(dmg.y, 0)),
                @intCast(dmg.w),
                @intCast(dmg.h),
            );
            stats.damage_count += 1;
        }
    }

    stats.fill_ops = adapter.fill_ops;
    stats.text_ops = adapter.text_ops;
    return stats;
}

test "translate_coords maps letterbox, dual-spread, longstrip scroll, zoom pan, and inverse hit-test" {
    const xform = ViewportTransform{
        .page_rect = ui_gfx.Rect.init(50, 100, 400, 600),
        .source_w = 800,
        .source_h = 1200,
        .scroll_y_px = 120,
        .zoom_scale_pct = 200,
        .zoom_pan_x = 40,
        .zoom_pan_y = 20,
        .viewport_w = 800,
        .viewport_h = 1200,
    };

    const sr = pageToScreenRect(xform, .{ .x = 200, .y = 300, .w = 100, .h = 80 }).?;
    try std.testing.expectEqual(@as(u16, 210), sr.x);
    try std.testing.expectEqual(@as(u16, 260), sr.y);
    try std.testing.expectEqual(@as(u16, 100), sr.w);
    try std.testing.expectEqual(@as(u16, 80), sr.h);

    const pt = screenToPagePoint(xform, 260, 300).?;
    try std.testing.expectEqual(@as(u16, 250), pt.x);
    try std.testing.expectEqual(@as(u16, 340), pt.y);

    try std.testing.expectEqual(@as(?ui_gfx.Rect, null), pageToScreenRect(xform, .{ .x = 10, .y = 0, .w = 50, .h = 30 }));
}

test "translate_coords renderOverlay uses fw_translate.overlay masks and skips white card on peek" {
    var fb: [320 * 240]u8 = @splat(0x77);
    var surf = ui_gfx.Surface.init(320, 240, &fb, .gray8);
    const th = ui_gfx.Theme.epaper_light;
    const ctx = ui_gfx.RenderCtx{ .surf = &surf, .theme = &th };

    var ov = overlay.TranslateOverlay.init(null);
    ov.enabled = true;
    ov.status = .ready;
    ov.bubble_count = 2;
    ov.bubbles[0] = overlay.TranslateOverlay.makeBubble(
        1,
        .{ .x = 20, .y = 20, .w = 120, .h = 80 },
        "Nani?!",
        "What?!",
        95,
        true,
    );
    ov.bubbles[0].shape = .ellipse;
    ov.bubbles[1] = overlay.TranslateOverlay.makeBubble(
        2,
        .{ .x = 180, .y = 20, .w = 100, .h = 80 },
        "Ikuzo!",
        "Let's go!",
        88,
        false,
    );
    ov.bubbles[1].show_original = true;

    var dmg: [8]ui_gfx.Rect = undefined;
    const stats = renderOverlay(&ov, ctx, ViewportTransform.identity(320, 240), &dmg);
    try std.testing.expectEqual(@as(usize, 1), stats.bubbles_drawn);
    try std.testing.expectEqual(@as(usize, 1), stats.bubbles_peeked);
    try std.testing.expectEqual(@as(usize, 2), stats.damage_count);
    try std.testing.expect(stats.fill_ops > 0);
    try std.testing.expect(stats.text_ops > 0);

    try std.testing.expect(fb[60 * 320 + 80] != 0x77);
    try std.testing.expectEqual(@as(u8, 0x77), fb[60 * 320 + 230]);
}
