//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Manga Panel-by-Panel Guided View (`guided_panels`):
//! - Lightweight iterative XY-cut gutter-projection panel segmentation on `gray8`
//!   supporting both light-paper and dark-flashback gutters
//! - RTL top-to-bottom reading-order sort (with LTR option) handling grids, 4-koma
//!   strips, and asymmetric tall+stacked manga layouts
//! - 4-quadrant fallback for full-bleed/borderless pages
//! - `GuidedPanelState` driving `reader.ZoomState` / `cbz_decoder.ZoomViewport` step-by-step.

const std = @import("std");
const reader_mod = @import("reader.zig");
const decoder = @import("cbz_decoder.zig");

pub const max_panels_per_page: usize = 16;

pub const ReadingOrder = enum(u8) {
    rtl = 0,
    ltr = 1,
};

pub const PanelRect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    pub fn right(self: PanelRect) u16 {
        return self.x +| self.w;
    }

    pub fn bottom(self: PanelRect) u16 {
        return self.y +| self.h;
    }

    pub fn isEmpty(self: PanelRect) bool {
        return self.w == 0 or self.h == 0;
    }

    /// Converts this panel into a `reader.ZoomState` framing the panel on `viewport_w x viewport_h`.
    pub fn toZoomState(self: PanelRect, img_w: u16, img_h: u16, viewport_w: u16, viewport_h: u16) reader_mod.ZoomState {
        var z = reader_mod.ZoomState{};
        if (self.isEmpty() or img_w == 0 or img_h == 0 or viewport_w == 0 or viewport_h == 0) return z;

        const scale_x: u32 = (@as(u32, img_w) * 100) / @max(@as(u32, self.w), 1);
        const scale_y: u32 = (@as(u32, img_h) * 100) / @max(@as(u32, self.h), 1);
        const fit_scale: u16 = @intCast(std.math.clamp(@min(scale_x, scale_y), reader_mod.min_zoom_pct, reader_mod.max_zoom_pct));
        z.scale_pct = fit_scale;

        const scaled_w: u32 = (@as(u32, viewport_w) * fit_scale) / 100;
        const scaled_h: u32 = (@as(u32, viewport_h) * fit_scale) / 100;
        const cx_scaled: i32 = @intCast(((@as(u64, self.x) * 2 + self.w) * scaled_w) / (@as(u64, img_w) * 2));
        const cy_scaled: i32 = @intCast(((@as(u64, self.y) * 2 + self.h) * scaled_h) / (@as(u64, img_h) * 2));
        z.pan_x = cx_scaled - @as(i32, viewport_w / 2);
        z.pan_y = cy_scaled - @as(i32, viewport_h / 2);
        z.clampPan(viewport_w, viewport_h);
        return z;
    }

    pub fn toZoomViewport(self: PanelRect, img_w: u16, img_h: u16, viewport_w: u16, viewport_h: u16) decoder.ZoomViewport {
        const z = self.toZoomState(img_w, img_h, viewport_w, viewport_h);
        return .{ .scale_pct = z.scale_pct, .pan_x = z.pan_x, .pan_y = z.pan_y };
    }

    pub fn toCropRect(self: PanelRect) decoder.CropRect {
        return .{ .x = self.x, .y = self.y, .w = self.w, .h = self.h };
    }
};

pub const SegmentConfig = struct {
    order: ReadingOrder = .rtl,
    white_threshold: u8 = 232,
    dark_threshold: u8 = 24,
    gutter_fill_pct: u8 = 94,
    min_gutter_px: u16 = 3,
    min_panel_pct: u8 = 10,
    pad_pct: u8 = 2,
    allow_dark_gutters: bool = true,
};

pub const PanelList = struct {
    panels: [max_panels_per_page]PanelRect = @splat(.{}),
    count: usize = 0,
    img_w: u16 = 0,
    img_h: u16 = 0,
    used_fallback: bool = false,

    pub fn slice(self: *const PanelList) []const PanelRect {
        return self.panels[0..self.count];
    }

    pub fn at(self: *const PanelList, idx: usize) ?PanelRect {
        if (idx >= self.count) return null;
        return self.panels[idx];
    }

    fn push(self: *PanelList, r: PanelRect) void {
        if (self.count >= max_panels_per_page or r.isEmpty()) return;
        self.panels[self.count] = r;
        self.count += 1;
    }
};

pub const StepOutcome = enum(u8) {
    inactive = 0,
    panel_changed = 1,
    next_page = 2,
    prev_page = 3,
};

pub const GuidedPanelState = struct {
    enabled: bool = false,
    order: ReadingOrder = .rtl,
    page_index: usize = 0,
    panel_index: usize = 0,
    panels: PanelList = .{},
    valid_for_page: bool = false,
    config: SegmentConfig = .{},

    pub fn init(enabled: bool, rtl: bool) GuidedPanelState {
        const ord: ReadingOrder = if (rtl) .rtl else .ltr;
        return .{
            .enabled = enabled,
            .order = ord,
            .config = .{ .order = ord },
        };
    }

    pub fn setEnabled(self: *GuidedPanelState, enabled: bool) void {
        self.enabled = enabled;
        if (!enabled) self.panel_index = 0;
    }

    pub fn setRtl(self: *GuidedPanelState, rtl: bool) void {
        const ord: ReadingOrder = if (rtl) .rtl else .ltr;
        if (self.order != ord) {
            self.order = ord;
            self.config.order = ord;
            self.valid_for_page = false;
        }
    }

    pub fn invalidate(self: *GuidedPanelState) void {
        self.valid_for_page = false;
    }

    /// Segments `pixels` (`w x h` gray8) for `page_index` and resets cursor to panel 0 (or end).
    pub noinline fn loadFromGray8(self: *GuidedPanelState, page_index: usize, pixels: []const u8, w: u16, h: u16) usize {
        self.config.order = self.order;
        self.panels = segmentPanelsGray8(pixels, w, h, self.config);
        self.page_index = page_index;
        self.valid_for_page = true;
        if (self.panel_index >= self.panels.count) self.panel_index = 0;
        return self.panels.count;
    }

    /// Populates the 4-quadrant fallback directly when full `gray8` pixels are unavailable.
    pub fn loadFallbackOnly(self: *GuidedPanelState, page_index: usize, w: u16, h: u16) usize {
        self.panels = buildFourQuadrantFallback(w, h, self.order);
        self.page_index = page_index;
        self.valid_for_page = true;
        if (self.panel_index >= self.panels.count) self.panel_index = 0;
        return self.panels.count;
    }

    pub fn panelCount(self: *const GuidedPanelState) usize {
        return self.panels.count;
    }

    pub fn currentPanel(self: *const GuidedPanelState) ?PanelRect {
        if (!self.enabled) return null;
        return self.panels.at(self.panel_index);
    }

    pub fn currentZoomState(self: *const GuidedPanelState, viewport_w: u16, viewport_h: u16) reader_mod.ZoomState {
        const p = self.currentPanel() orelse return .{};
        return p.toZoomState(self.panels.img_w, self.panels.img_h, viewport_w, viewport_h);
    }

    pub fn currentZoomViewport(self: *const GuidedPanelState, viewport_w: u16, viewport_h: u16) decoder.ZoomViewport {
        const p = self.currentPanel() orelse return .{};
        return p.toZoomViewport(self.panels.img_w, self.panels.img_h, viewport_w, viewport_h);
    }

    pub fn enterPageFromStart(self: *GuidedPanelState) void {
        self.panel_index = 0;
    }

    pub fn enterPageFromEnd(self: *GuidedPanelState) void {
        self.panel_index = self.panels.count -| 1;
    }

    pub fn stepNext(self: *GuidedPanelState) StepOutcome {
        if (!self.enabled or self.panels.count == 0) return .inactive;
        if (self.panel_index + 1 < self.panels.count) {
            self.panel_index += 1;
            return .panel_changed;
        }
        return .next_page;
    }

    pub fn stepPrev(self: *GuidedPanelState) StepOutcome {
        if (!self.enabled or self.panels.count == 0) return .inactive;
        if (self.panel_index > 0) {
            self.panel_index -= 1;
            return .panel_changed;
        }
        return .prev_page;
    }
};

const GutterKind = enum(u8) { light, dark };

inline fn isGutterPx(v: u8, kind: GutterKind, cfg: SegmentConfig) bool {
    return switch (kind) {
        .light => v >= cfg.white_threshold,
        .dark => v <= cfg.dark_threshold,
    };
}

fn detectGutterKind(pixels: []const u8, w: usize, h: usize, cfg: SegmentConfig) GutterKind {
    if (!cfg.allow_dark_gutters or w == 0 or h == 0) return .light;
    var sum: u64 = 0;
    var cnt: u64 = 0;
    const step_x = @max(w / 32, 1);
    const step_y = @max(h / 32, 1);
    var x: usize = 0;
    while (x < w) : (x += step_x) {
        sum += pixels[x];
        sum += pixels[(h - 1) * w + x];
        cnt += 2;
    }
    var y: usize = 0;
    while (y < h) : (y += step_y) {
        sum += pixels[y * w];
        sum += pixels[y * w + (w - 1)];
        cnt += 2;
    }
    const avg = if (cnt > 0) sum / cnt else 255;
    return if (avg <= cfg.dark_threshold + 16) .dark else .light;
}

fn isRowGutter(pixels: []const u8, w: usize, r: PanelRect, y: usize, kind: GutterKind, cfg: SegmentConfig) bool {
    const rw: usize = r.w;
    if (rw == 0) return true;
    const step = @max(rw / 64, 1);
    const row = pixels[y * w ..];
    var total: usize = 0;
    var g_cnt: usize = 0;
    var x: usize = r.x;
    const x_end: usize = r.right();
    while (x < x_end) : (x += step) {
        total += 1;
        if (isGutterPx(row[x], kind, cfg)) g_cnt += 1;
    }
    return total == 0 or (g_cnt * 100 >= total * cfg.gutter_fill_pct);
}

fn isColGutter(pixels: []const u8, w: usize, r: PanelRect, x: usize, kind: GutterKind, cfg: SegmentConfig) bool {
    const rh: usize = r.h;
    if (rh == 0) return true;
    const step = @max(rh / 64, 1);
    var total: usize = 0;
    var g_cnt: usize = 0;
    var y: usize = r.y;
    const y_end: usize = r.bottom();
    while (y < y_end) : (y += step) {
        total += 1;
        if (isGutterPx(pixels[y * w + x], kind, cfg)) g_cnt += 1;
    }
    return total == 0 or (g_cnt * 100 >= total * cfg.gutter_fill_pct);
}

fn trimGutterBox(pixels: []const u8, w: usize, r: PanelRect, kind: GutterKind, cfg: SegmentConfig) PanelRect {
    if (r.isEmpty()) return .{};
    var y0: usize = r.y;
    var y1: usize = r.bottom();
    while (y0 < y1 and isRowGutter(pixels, w, r, y0, kind, cfg)) : (y0 += 1) {}
    while (y1 > y0 and isRowGutter(pixels, w, r, y1 - 1, kind, cfg)) : (y1 -= 1) {}
    if (y0 >= y1) return .{};

    const y_rect = PanelRect{ .x = r.x, .y = @intCast(y0), .w = r.w, .h = @intCast(y1 - y0) };
    var x0: usize = y_rect.x;
    var x1: usize = y_rect.right();
    while (x0 < x1 and isColGutter(pixels, w, y_rect, x0, kind, cfg)) : (x0 += 1) {}
    while (x1 > x0 and isColGutter(pixels, w, y_rect, x1 - 1, kind, cfg)) : (x1 -= 1) {}
    if (x0 >= x1) return .{};
    return .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0) };
}

fn splitRegionAxis(
    pixels: []const u8,
    w: usize,
    r: PanelRect,
    horizontal: bool,
    kind: GutterKind,
    cfg: SegmentConfig,
    min_gut: usize,
    min_seg: usize,
    out: *[max_panels_per_page]PanelRect,
) usize {
    const start: usize = if (horizontal) r.y else r.x;
    const end: usize = if (horizontal) r.bottom() else r.right();
    if (end <= start + min_seg * 2) return 0;

    var cuts: [max_panels_per_page]usize = undefined;
    var cut_n: usize = 0;

    var run_start: ?usize = null;
    var pos: usize = start;
    while (pos < end) : (pos += 1) {
        const is_g = if (horizontal)
            isRowGutter(pixels, w, r, pos, kind, cfg)
        else
            isColGutter(pixels, w, r, pos, kind, cfg);
        if (is_g) {
            if (run_start == null) run_start = pos;
        } else if (run_start) |rs| {
            const run_len = pos - rs;
            const prev_edge = if (cut_n == 0) start else cuts[cut_n - 1];
            if (run_len >= min_gut and rs > prev_edge + min_seg and end > pos + min_seg) {
                if (cut_n < cuts.len) {
                    cuts[cut_n] = rs + run_len / 2;
                    cut_n += 1;
                }
            }
            run_start = null;
        }
    }
    if (cut_n == 0) return 0;

    var out_n: usize = 0;
    var seg_start: usize = start;
    for (0..cut_n + 1) |i| {
        const seg_end = if (i < cut_n) cuts[i] else end;
        if (seg_end > seg_start and out_n < out.len) {
            const sub = if (horizontal)
                PanelRect{ .x = r.x, .y = @intCast(seg_start), .w = r.w, .h = @intCast(seg_end - seg_start) }
            else
                PanelRect{ .x = @intCast(seg_start), .y = r.y, .w = @intCast(seg_end - seg_start), .h = r.h };
            const trimmed = trimGutterBox(pixels, w, sub, kind, cfg);
            if (!trimmed.isEmpty()) {
                out[out_n] = trimmed;
                out_n += 1;
            }
        }
        seg_start = seg_end;
    }
    return if (out_n >= 2) out_n else 0;
}

/// Builds a 4-quadrant reading fallback (with 4% overlap) for full-bleed/borderless pages.
pub fn buildFourQuadrantFallback(w: u16, h: u16, order: ReadingOrder) PanelList {
    var list = PanelList{ .img_w = w, .img_h = h, .used_fallback = true };
    if (w == 0 or h == 0) return list;
    const hw: u16 = @max(w / 2, 1);
    const hh: u16 = @max(h / 2, 1);
    const ov_x: u16 = @min(@as(u16, @intCast((@as(u32, w) * 4) / 100)), hw -| 1);
    const ov_y: u16 = @min(@as(u16, @intCast((@as(u32, h) * 4) / 100)), hh -| 1);

    const tl = PanelRect{ .x = 0, .y = 0, .w = @min(hw +| ov_x, w), .h = @min(hh +| ov_y, h) };
    const tr = PanelRect{ .x = hw -| ov_x, .y = 0, .w = w -| (hw -| ov_x), .h = @min(hh +| ov_y, h) };
    const bl = PanelRect{ .x = 0, .y = hh -| ov_y, .w = @min(hw +| ov_x, w), .h = h -| (hh -| ov_y) };
    const br = PanelRect{ .x = hw -| ov_x, .y = hh -| ov_y, .w = w -| (hw -| ov_x), .h = h -| (hh -| ov_y) };

    if (order == .rtl) {
        list.push(tr);
        list.push(tl);
        list.push(br);
        list.push(bl);
    } else {
        list.push(tl);
        list.push(tr);
        list.push(bl);
        list.push(br);
    }
    return list;
}

fn padPanel(r: PanelRect, img_w: u16, img_h: u16, pad_pct: u8) PanelRect {
    if (pad_pct == 0) return r;
    const px: u16 = @intCast((@as(u32, img_w) * pad_pct) / 100);
    const py: u16 = @intCast((@as(u32, img_h) * pad_pct) / 100);
    const x0 = r.x -| px;
    const y0 = r.y -| py;
    const x1 = @min(r.right() +| px, img_w);
    const y1 = @min(r.bottom() +| py, img_h);
    return .{ .x = x0, .y = y0, .w = x1 -| x0, .h = y1 -| y0 };
}

/// Sorts panels top-to-bottom into horizontal bands, then RTL (or LTR) within each band.
fn sortPanelsReadingOrder(panels: []PanelRect, order: ReadingOrder) void {
    if (panels.len <= 1) return;
    // Step 1: insertion sort by top Y ascending (then reading X).
    var i: usize = 1;
    while (i < panels.len) : (i += 1) {
        const key = panels[i];
        var j: usize = i;
        while (j > 0 and panels[j - 1].y > key.y) : (j -= 1) {
            panels[j] = panels[j - 1];
        }
        panels[j] = key;
    }

    // Step 2: group overlapping vertical bands and sort each band by X (desc for RTL, asc for LTR).
    var start: usize = 0;
    while (start < panels.len) {
        var band_bottom: u16 = panels[start].bottom();
        var end: usize = start + 1;
        while (end < panels.len) : (end += 1) {
            const p = panels[end];
            const ov = band_bottom -| p.y;
            if (ov * 3 >= p.h) {
                band_bottom = @max(band_bottom, p.bottom());
            } else break;
        }
        var a: usize = start + 1;
        while (a < end) : (a += 1) {
            const key = panels[a];
            const key_cx: u32 = @as(u32, key.x) * 2 + key.w;
            var b: usize = a;
            while (b > start) : (b -= 1) {
                const prev = panels[b - 1];
                const prev_cx: u32 = @as(u32, prev.x) * 2 + prev.w;
                const same_col = @abs(@as(i64, prev_cx) - @as(i64, key_cx)) <= @max(prev.w, key.w) / 2;
                const comes_before = if (same_col)
                    key.y < prev.y
                else if (order == .rtl)
                    key_cx > prev_cx
                else
                    key_cx < prev_cx;
                if (!comes_before) break;
                panels[b] = prev;
            }
            panels[b] = key;
        }
        start = end;
    }
}

/// Segments a `w x h` 8-bit grayscale manga page into reading-order panels via iterative
/// XY-cut gutter projection, falling back to 4 quadrants on full-bleed pages.
pub noinline fn segmentPanelsGray8(pixels: []const u8, w: u16, h: u16, cfg: SegmentConfig) PanelList {
    if (w < 8 or h < 8 or pixels.len < @as(usize, w) * @as(usize, h)) {
        return buildFourQuadrantFallback(w, h, cfg.order);
    }

    const kind = detectGutterKind(pixels, w, h, cfg);
    const full = PanelRect{ .x = 0, .y = 0, .w = w, .h = h };
    const root = trimGutterBox(pixels, w, full, kind, cfg);
    if (root.isEmpty()) return buildFourQuadrantFallback(w, h, cfg.order);

    const min_panel_w: usize = @max((@as(usize, w) * cfg.min_panel_pct) / 100, 4);
    const min_panel_h: usize = @max((@as(usize, h) * cfg.min_panel_pct) / 100, 4);
    const min_gut_x: usize = @max(@as(usize, cfg.min_gutter_px), @as(usize, w) / 250);
    const min_gut_y: usize = @max(@as(usize, cfg.min_gutter_px), @as(usize, h) / 250);

    var pending: [max_panels_per_page]PanelRect = undefined;
    var pend_n: usize = 1;
    pending[0] = root;

    var result = PanelList{ .img_w = w, .img_h = h, .used_fallback = false };
    var subs: [max_panels_per_page]PanelRect = undefined;

    while (pend_n > 0) {
        pend_n -= 1;
        const cur = pending[pend_n];
        if (result.count + pend_n + 1 >= max_panels_per_page) {
            result.push(cur);
            continue;
        }

        // Try horizontal cut first (standard manga tier rows), then vertical cut.
        var n_sub = splitRegionAxis(pixels, w, cur, true, kind, cfg, min_gut_y, min_panel_h, &subs);
        if (n_sub < 2) {
            n_sub = splitRegionAxis(pixels, w, cur, false, kind, cfg, min_gut_x, min_panel_w, &subs);
        }

        if (n_sub >= 2 and pend_n + n_sub <= max_panels_per_page) {
            var k: usize = n_sub;
            while (k > 0) {
                k -= 1;
                pending[pend_n] = subs[k];
                pend_n += 1;
            }
        } else {
            result.push(cur);
        }
    }

    if (result.count <= 1) {
        return buildFourQuadrantFallback(w, h, cfg.order);
    }

    for (result.panels[0..result.count]) |*p| {
        p.* = padPanel(p.*, w, h, cfg.pad_pct);
    }
    sortPanelsReadingOrder(result.panels[0..result.count], cfg.order);
    return result;
}

test "segmentPanelsGray8 detects 2x2 manga grid and sorts RTL top-to-bottom (and LTR option)" {
    const w: u16 = 120;
    const h: u16 = 160;
    var img: [120 * 160]u8 = @splat(255);
    const drawBox = struct {
        fn put(buf: []u8, x0: usize, y0: usize, bw: usize, bh: usize, val: u8) void {
            for (y0..y0 + bh) |y| {
                for (x0..x0 + bw) |x| buf[y * 120 + x] = val;
            }
        }
    }.put;

    // 4 ink panels with clean 10px white gutters between them.
    drawBox(&img, 10, 10, 45, 65, 30); // TL
    drawBox(&img, 65, 10, 45, 65, 30); // TR
    drawBox(&img, 10, 85, 45, 65, 30); // BL
    drawBox(&img, 65, 85, 45, 65, 30); // BR

    const rtl = segmentPanelsGray8(&img, w, h, .{ .order = .rtl, .pad_pct = 0 });
    try std.testing.expect(!rtl.used_fallback);
    try std.testing.expectEqual(@as(usize, 4), rtl.count);
    // RTL order: TR -> TL -> BR -> BL
    try std.testing.expect(rtl.panels[0].x > rtl.panels[1].x);
    try std.testing.expect(rtl.panels[0].y < rtl.panels[2].y);
    try std.testing.expect(rtl.panels[2].x > rtl.panels[3].x);

    const ltr = segmentPanelsGray8(&img, w, h, .{ .order = .ltr, .pad_pct = 0 });
    try std.testing.expectEqual(@as(usize, 4), ltr.count);
    // LTR order: TL -> TR -> BL -> BR
    try std.testing.expect(ltr.panels[0].x < ltr.panels[1].x);
    try std.testing.expect(ltr.panels[2].x < ltr.panels[3].x);
}

test "segmentPanelsGray8 handles dark-gutter flashback pages and full-bleed 4-quadrant fallback" {
    const w: u16 = 100;
    const h: u16 = 140;
    // Full-bleed page (solid mid-gray art, zero gutters) -> 4-quadrant fallback in RTL order.
    var bleed: [100 * 140]u8 = @splat(110);
    const fb = segmentPanelsGray8(&bleed, w, h, .{ .order = .rtl });
    try std.testing.expect(fb.used_fallback);
    try std.testing.expectEqual(@as(usize, 4), fb.count);
    try std.testing.expect(fb.panels[0].x > fb.panels[1].x);
    try std.testing.expect(fb.panels[0].y == 0 and fb.panels[2].y > 0);

    // Dark-background 3-tier vertical strip (4-koma / flashback style).
    var dark: [100 * 140]u8 = @splat(8);
    for ([3]usize{ 8, 52, 96 }) |y0| {
        for (y0..y0 + 34) |y| {
            for (10..90) |x| dark[y * 100 + x] = 200;
        }
    }
    const tiers = segmentPanelsGray8(&dark, w, h, .{ .order = .rtl, .pad_pct = 0 });
    try std.testing.expect(!tiers.used_fallback);
    try std.testing.expectEqual(@as(usize, 3), tiers.count);
    try std.testing.expect(tiers.panels[0].y < tiers.panels[1].y);
    try std.testing.expect(tiers.panels[1].y < tiers.panels[2].y);
}

test "GuidedPanelState drives ZoomState step-by-step across panels and signals page turns" {
    var st = GuidedPanelState.init(true, true);
    _ = st.loadFallbackOnly(2, 1000, 1400);
    try std.testing.expectEqual(@as(usize, 4), st.panelCount());

    const z0 = st.currentZoomState(1072, 1448);
    try std.testing.expect(z0.scale_pct >= 180);
    // Panel 0 in RTL fallback is Top-Right: pan_x > 0, pan_y == 0.
    try std.testing.expect(z0.pan_x > 0);
    try std.testing.expectEqual(@as(i32, 0), z0.pan_y);

    try std.testing.expectEqual(StepOutcome.prev_page, st.stepPrev());
    try std.testing.expectEqual(StepOutcome.panel_changed, st.stepNext());
    const z1 = st.currentZoomState(1072, 1448);
    // Panel 1 in RTL fallback is Top-Left: pan_x == 0.
    try std.testing.expectEqual(@as(i32, 0), z1.pan_x);

    try std.testing.expectEqual(StepOutcome.panel_changed, st.stepNext());
    try std.testing.expectEqual(StepOutcome.panel_changed, st.stepNext());
    try std.testing.expectEqual(StepOutcome.next_page, st.stepNext());
}
