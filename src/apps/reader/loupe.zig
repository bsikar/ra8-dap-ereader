//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Magnifier Loupe engine and partial-refresh renderer for fixed-layout
//! pages (PDF, DjVu, CBZ, RBOOK):
//! - `.circle_lens`: hold-and-drag circular lens offset ABOVE fingertip so the finger
//!   never occludes the inspected target, rendered with `ui_gfx.strokeCircleAA` +
//!   hollow-center crosshair directly from full-res `gray8_scratch` or `ui_gfx.Surface`
//! - `.split_top`: 1-tap pinned 250-400% zoom strip at top of viewport with live
//!   magnification stepping (`200/250/300/400%`), hit-testing, and partial `.du`/`.du4`
//!   dirty-rect tracking.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_pdf = @import("fw_pdf");
const image_enhance = @import("image_enhance.zig");

pub const mag_steps = [_]u16{ 200, 250, 300, 400 };
pub const default_mag_pct: u16 = 250;
pub const default_lens_radius_px: u16 = 132;
pub const default_finger_offset_y_px: u16 = 176;
pub const default_split_strip_h_px: u16 = 340;
pub const split_toolbar_h_px: u16 = 48;

pub const LoupeMode = enum(u8) {
    inactive = 0,
    circle_lens = 1,
    split_top = 2,
};

pub const LoupeRefreshHint = enum(u8) {
    none = 0,
    du_partial = 1,
    du4_partial = 2,
    gc16_restore = 3,
};

pub const LoupeHit = enum(u8) {
    none = 0,
    lens_body = 1,
    split_strip = 2,
    btn_pin_toggle = 3,
    btn_mag_cycle = 4,
    btn_close = 5,
    page_target = 6,
};

pub const LoupeSource = union(enum) {
    gray8: struct {
        pixels: []const u8,
        width: u16,
        height: u16,
        page_rect: ui_gfx.Rect,
    },
    surface: struct {
        surf: *const ui_gfx.Surface,
        page_rect: ui_gfx.Rect,
    },
};

pub const LoupeSplitLayout = struct {
    strip_rect: ui_gfx.Rect = .{},
    view_rect: ui_gfx.Rect = .{},
    bar_rect: ui_gfx.Rect = .{},
    btn_mag: ui_gfx.Rect = .{},
    btn_pin: ui_gfx.Rect = .{},
    btn_close: ui_gfx.Rect = .{},
    dirty_rect: ui_gfx.Rect = .{},
};

pub const LoupeState = struct {
    mode: LoupeMode = .inactive,
    target_x: u16 = 0,
    target_y: u16 = 0,
    lens_cx: i32 = 0,
    lens_cy: i32 = 0,
    lens_radius: u16 = default_lens_radius_px,
    finger_offset_y: u16 = default_finger_offset_y_px,
    mag_pct: u16 = default_mag_pct,
    split_strip_h: u16 = default_split_strip_h_px,
    show_crosshair: bool = true,
    prev_bounds: ui_gfx.Rect = .{},
    dirty_rect: ui_gfx.Rect = .{},
    refresh_hint: LoupeRefreshHint = .none,

    pub fn init() LoupeState {
        return .{};
    }

    pub fn isActive(self: *const LoupeState) bool {
        return self.mode != .inactive;
    }

    /// Activates `.circle_lens` offset above `(finger_x, finger_y)` so fingertip never occludes target.
    pub fn beginCircle(self: *LoupeState, finger_x: u16, finger_y: u16, viewport: ui_gfx.Rect) void {
        self.mode = .circle_lens;
        self.target_x = clampCoord(finger_x, viewport.x, viewport.right());
        self.target_y = clampCoord(finger_y, viewport.y, viewport.bottom());
        self.recomputeLensCenter(viewport);
        const cur = self.activeBounds(viewport);
        self.dirty_rect = if (self.prev_bounds.isEmpty()) cur else self.prev_bounds.unionWith(cur);
        self.prev_bounds = cur;
        self.refresh_hint = .du4_partial;
    }

    /// Updates target while dragging finger; returns true if target or lens moved.
    pub fn updateDrag(self: *LoupeState, finger_x: u16, finger_y: u16, viewport: ui_gfx.Rect) bool {
        if (self.mode == .inactive) return false;
        const nx = clampCoord(finger_x, viewport.x, viewport.right());
        const ny = clampCoord(finger_y, viewport.y, viewport.bottom());
        if (nx == self.target_x and ny == self.target_y) return false;
        self.target_x = nx;
        self.target_y = ny;
        if (self.mode == .circle_lens) {
            self.recomputeLensCenter(viewport);
        }
        const cur = self.activeBounds(viewport);
        self.dirty_rect = if (self.prev_bounds.isEmpty()) cur else self.prev_bounds.unionWith(cur);
        self.prev_bounds = cur;
        self.refresh_hint = .du_partial;
        return true;
    }

    /// Pins a 250-400% `.split_top` zoom strip aimed at `(target_x, target_y)`.
    pub fn pinSplitTop(self: *LoupeState, target_x: u16, target_y: u16, viewport: ui_gfx.Rect) void {
        self.mode = .split_top;
        self.target_x = clampCoord(target_x, viewport.x, viewport.right());
        self.target_y = clampCoord(target_y, viewport.y, viewport.bottom());
        if (self.mag_pct < 250) self.mag_pct = 250;
        const cur = self.activeBounds(viewport);
        self.dirty_rect = if (self.prev_bounds.isEmpty()) cur else self.prev_bounds.unionWith(cur);
        self.prev_bounds = cur;
        self.refresh_hint = .du4_partial;
    }

    /// 1-tap toggle between `.circle_lens` and `.split_top` (or enters `.split_top` from `.inactive`).
    pub fn toggleSplitTop(self: *LoupeState, viewport: ui_gfx.Rect) void {
        switch (self.mode) {
            .inactive => {
                const cx = viewport.x +| viewport.w / 2;
                const cy = viewport.y +| viewport.h / 2;
                self.pinSplitTop(cx, cy, viewport);
            },
            .circle_lens => self.pinSplitTop(self.target_x, self.target_y, viewport),
            .split_top => self.beginCircle(self.target_x, self.target_y, viewport),
        }
    }

    /// Dismisses the loupe and records restore dirty bounds with `.gc16_restore`.
    pub fn dismiss(self: *LoupeState) void {
        if (self.mode == .inactive) return;
        self.mode = .inactive;
        self.dirty_rect = self.prev_bounds;
        self.prev_bounds = .{};
        self.refresh_hint = .gc16_restore;
    }

    /// Cycles magnification through `200 -> 250 -> 300 -> 400` (`250..400` in `.split_top`).
    pub fn cycleMagnification(self: *LoupeState) u16 {
        const min_m: u16 = if (self.mode == .split_top) 250 else 200;
        for (mag_steps, 0..) |step, idx| {
            if (step == self.mag_pct) {
                const nxt = mag_steps[(idx + 1) % mag_steps.len];
                self.mag_pct = if (nxt < min_m) min_m else nxt;
                self.refresh_hint = .du4_partial;
                return self.mag_pct;
            }
        }
        self.mag_pct = default_mag_pct;
        self.refresh_hint = .du4_partial;
        return self.mag_pct;
    }

    /// Sets magnification snapping to the closest supported step (`200/250/300/400%`).
    pub fn setMagnification(self: *LoupeState, pct: u16) void {
        const min_m: u16 = if (self.mode == .split_top) 250 else 200;
        var best: u16 = min_m;
        var best_dist: u32 = std.math.maxInt(u32);
        for (mag_steps) |step| {
            if (step < min_m) continue;
            const d: u32 = if (pct >= step) pct - step else step - pct;
            if (d < best_dist) {
                best_dist = d;
                best = step;
            }
        }
        self.mag_pct = best;
        self.refresh_hint = .du4_partial;
    }

    pub fn effectiveRadius(self: *const LoupeState, viewport: ui_gfx.Rect) u16 {
        const max_r: u16 = @min(viewport.w, viewport.h) / 3;
        return @max(@min(self.lens_radius, @max(max_r, 12)), 12);
    }

    fn recomputeLensCenter(self: *LoupeState, viewport: ui_gfx.Rect) void {
        const r: i32 = self.effectiveRadius(viewport);
        const pad: i32 = r + 6;
        const vx0: i32 = viewport.x;
        const vy0: i32 = viewport.y;
        const vx1: i32 = @as(i32, viewport.x) + @as(i32, viewport.w);
        const vy1: i32 = @as(i32, viewport.y) + @as(i32, viewport.h);

        const min_cx = @min(vx0 + pad, vx0 + @divTrunc(@as(i32, viewport.w), 2));
        const max_cx = @max(vx1 - pad, min_cx);
        self.lens_cx = std.math.clamp(@as(i32, self.target_x), min_cx, max_cx);

        const off_y: i32 = @max(@as(i32, self.finger_offset_y), r + 32);
        const above_y = @as(i32, self.target_y) - off_y;
        const below_y = @as(i32, self.target_y) + off_y;
        const min_cy = @min(vy0 + pad, vy0 + @divTrunc(@as(i32, viewport.h), 2));
        const max_cy = @max(vy1 - pad, min_cy);

        if (above_y >= min_cy) {
            self.lens_cy = above_y;
        } else if (below_y <= max_cy) {
            // Near top edge: flip lens cleanly below fingertip so finger still never occludes lens.
            self.lens_cy = below_y;
        } else {
            self.lens_cy = std.math.clamp(above_y, min_cy, max_cy);
        }
    }

    /// Bounding rectangle covering the circular lens + AA bezel + target reticle.
    pub fn lensBounds(self: *const LoupeState, viewport: ui_gfx.Rect) ui_gfx.Rect {
        if (self.mode != .circle_lens) return .{};
        const r: i32 = @as(i32, self.effectiveRadius(viewport)) + 8;
        const x0 = @max(self.lens_cx - r, @as(i32, viewport.x));
        const y0 = @max(self.lens_cy - r, @as(i32, viewport.y));
        const x1 = @min(self.lens_cx + r + 1, @as(i32, viewport.x) + @as(i32, viewport.w));
        const y1 = @min(self.lens_cy + r + 1, @as(i32, viewport.y) + @as(i32, viewport.h));
        var box = if (x1 > x0 and y1 > y0)
            ui_gfx.Rect.init(@intCast(x0), @intCast(y0), @intCast(x1 - x0), @intCast(y1 - y0))
        else
            ui_gfx.Rect{};
        const tx0: u16 = self.target_x -| 8;
        const ty0: u16 = self.target_y -| 8;
        const target_box = ui_gfx.Rect.init(tx0, ty0, 17, 17).clamp(viewport.right(), viewport.bottom());
        box = box.unionWith(target_box);
        return box.intersect(viewport);
    }

    /// Computes `.split_top` pinned zoom strip + toolbar pill geometry.
    pub fn computeSplitLayout(self: *const LoupeState, viewport: ui_gfx.Rect) LoupeSplitLayout {
        if (viewport.isEmpty()) return .{};
        const max_strip = @max(viewport.h / 2, @min(viewport.h, 80));
        const sh = @min(@max(self.split_strip_h, 80), max_strip);
        const strip = ui_gfx.Rect.init(viewport.x, viewport.y, viewport.w, sh);
        const bar_h: u16 = @min(split_toolbar_h_px, sh / 3);
        const split = strip.splitTop(bar_h);
        const bar = split.top;
        const view = split.rest;

        const pad: u16 = @min(@as(u16, 10), bar.w / 20);
        const pill_h: u16 = bar.h -| 10;
        const pill_y: u16 = bar.y +| (bar.h -| pill_h) / 2;
        const btn_w: u16 = @min(@as(u16, 108), @max(bar.w / 5, 36));
        const close_w: u16 = @min(@as(u16, 92), @max(bar.w / 6, 32));

        const btn_close = ui_gfx.Rect.init(bar.right() -| pad -| close_w, pill_y, close_w, pill_h);
        const btn_pin = ui_gfx.Rect.init(btn_close.x -| pad -| btn_w, pill_y, btn_w, pill_h);
        const btn_mag = ui_gfx.Rect.init(btn_pin.x -| pad -| btn_w, pill_y, btn_w, pill_h);

        return .{
            .strip_rect = strip,
            .view_rect = view,
            .bar_rect = bar,
            .btn_mag = btn_mag,
            .btn_pin = btn_pin,
            .btn_close = btn_close,
            .dirty_rect = strip,
        };
    }

    pub fn activeBounds(self: *const LoupeState, viewport: ui_gfx.Rect) ui_gfx.Rect {
        return switch (self.mode) {
            .inactive => .{},
            .circle_lens => self.lensBounds(viewport),
            .split_top => self.computeSplitLayout(viewport).dirty_rect,
        };
    }

    /// Hit-tests `(x, y)` against active loupe controls and page target region.
    pub fn hitTest(self: *const LoupeState, x: u16, y: u16, viewport: ui_gfx.Rect) LoupeHit {
        switch (self.mode) {
            .inactive => return .none,
            .circle_lens => {
                const dx: i64 = @as(i64, x) - self.lens_cx;
                const dy: i64 = @as(i64, y) - self.lens_cy;
                const r: i64 = self.effectiveRadius(viewport);
                if (dx * dx + dy * dy <= r * r) return .lens_body;
                return if (viewport.contains(x, y)) .page_target else .none;
            },
            .split_top => {
                const lo = self.computeSplitLayout(viewport);
                if (lo.btn_close.contains(x, y)) return .btn_close;
                if (lo.btn_pin.contains(x, y)) return .btn_pin_toggle;
                if (lo.btn_mag.contains(x, y)) return .btn_mag_cycle;
                if (lo.strip_rect.contains(x, y)) return .split_strip;
                return if (viewport.contains(x, y)) .page_target else .none;
            },
        }
    }

    /// Handles a tap at `(x, y)` when the loupe is active and returns the hit action.
    pub fn handleTap(self: *LoupeState, x: u16, y: u16, viewport: ui_gfx.Rect) LoupeHit {
        const hit = self.hitTest(x, y, viewport);
        switch (hit) {
            .btn_close => self.dismiss(),
            .btn_pin_toggle => self.toggleSplitTop(viewport),
            .btn_mag_cycle => _ = self.cycleMagnification(),
            .lens_body => self.pinSplitTop(self.target_x, self.target_y, viewport),
            .page_target => {
                if (self.mode == .split_top) {
                    _ = self.updateDrag(x, y, viewport);
                } else if (self.mode == .circle_lens) {
                    self.dismiss();
                }
            },
            .split_strip, .none => {},
        }
        return hit;
    }

    /// Computes a PDF user-space `CropBox` for lossless vector PDF re-rasterization inside a loupe.
    pub fn computePdfLoupeCropBox(
        self: *const LoupeState,
        crop_box: fw_pdf.Rect,
        rotate: i32,
        page_rect: ui_gfx.Rect,
        lens_w: u16,
        lens_h: u16,
    ) fw_pdf.Rect {
        if (page_rect.isEmpty() or lens_w == 0 or lens_h == 0) return crop_box;
        const bw = crop_box.x1 - crop_box.x0;
        const bh = crop_box.y1 - crop_box.y0;
        if (bw <= 0 or bh <= 0) return crop_box;

        const mag_f: f32 = @as(f32, @floatFromInt(@max(self.mag_pct, 100))) / 100.0;
        const pw: f32 = @floatFromInt(page_rect.w);
        const ph: f32 = @floatFromInt(page_rect.h);
        const cx_rel: f32 = (@as(f32, @floatFromInt(self.target_x -| page_rect.x))) / pw;
        const cy_rel: f32 = (@as(f32, @floatFromInt(self.target_y -| page_rect.y))) / ph;
        const half_u: f32 = (@as(f32, @floatFromInt(lens_w)) / mag_f) / (2.0 * pw);
        const half_v: f32 = (@as(f32, @floatFromInt(lens_h)) / mag_f) / (2.0 * ph);

        const fu0 = std.math.clamp(cx_rel - half_u, 0.0, 0.99);
        const fu1 = std.math.clamp(cx_rel + half_u, fu0 + 0.01, 1.0);
        const fv0 = std.math.clamp(cy_rel - half_v, 0.0, 0.99);
        const fv1 = std.math.clamp(cy_rel + half_v, fv0 + 0.01, 1.0);

        return switch (@mod(rotate, 360)) {
            90 => .{ .x0 = crop_box.x0 + fv0 * bw, .x1 = crop_box.x0 + fv1 * bw, .y0 = crop_box.y0 + fu0 * bh, .y1 = crop_box.y0 + fu1 * bh },
            180 => .{ .x0 = crop_box.x1 - fu1 * bw, .x1 = crop_box.x1 - fu0 * bw, .y0 = crop_box.y0 + fv0 * bh, .y1 = crop_box.y0 + fv1 * bh },
            270 => .{ .x0 = crop_box.x1 - fv1 * bw, .x1 = crop_box.x1 - fv0 * bw, .y0 = crop_box.y1 - fu1 * bh, .y1 = crop_box.y1 - fu0 * bh },
            else => .{ .x0 = crop_box.x0 + fu0 * bw, .x1 = crop_box.x0 + fu1 * bw, .y0 = crop_box.y1 - fv1 * bh, .y1 = crop_box.y1 - fv0 * bh },
        };
    }

    /// Renders the active loupe (`.circle_lens` or `.split_top`) onto `dst` from `src`.
    pub noinline fn render(
        self: *LoupeState,
        dst: *ui_gfx.Surface,
        src: LoupeSource,
        viewport: ui_gfx.Rect,
        enhance: ?image_enhance.ImageEnhanceSettings,
    ) bool {
        if (self.mode == .inactive or viewport.isEmpty()) return false;
        const lut_val = if (enhance) |e| if (!e.isLutIdentity()) e.buildLumaLut() else undefined else undefined;
        const lut_ptr: ?*const [256]u8 = if (enhance) |e| if (!e.isLutIdentity()) &lut_val else null else null;

        switch (self.mode) {
            .inactive => return false,
            .circle_lens => {
                self.renderCircleLens(dst, src, viewport, lut_ptr);
                return true;
            },
            .split_top => {
                self.renderSplitTop(dst, src, viewport, lut_ptr);
                return true;
            },
        }
    }

    noinline fn renderCircleLens(
        self: *LoupeState,
        dst: *ui_gfx.Surface,
        src: LoupeSource,
        viewport: ui_gfx.Rect,
        lut: ?*const [256]u8,
    ) void {
        const r: i32 = self.effectiveRadius(viewport);
        const r2: i64 = @as(i64, r) * r;
        const mag: i32 = @max(@as(i32, self.mag_pct), 100);
        const inv_fp: i64 = @divTrunc(@as(i64, 100) << 16, mag);
        const cw: i32 = dst.width();
        const ch: i32 = dst.height();

        // Traverse rows away from target_y first so in-place (src == dst) magnification never clobbers unread source rows.
        const top_down = self.lens_cy <= @as(i32, self.target_y);
        var step_i: i32 = 0;
        const total_rows: i32 = r * 2 + 1;
        while (step_i < total_rows) : (step_i += 1) {
            const dy: i32 = if (top_down) (-r + step_i) else (r - step_i);
            const py = self.lens_cy + dy;
            if (py < @as(i32, viewport.y) or py >= @min(ch, @as(i32, viewport.bottom()))) continue;
            const dy2: i64 = @as(i64, dy) * dy;
            if (dy2 > r2) continue;
            const max_dx: i32 = @intCast(std.math.sqrt(@as(u64, @intCast(r2 - dy2))));
            const sy_fp: i64 = (@as(i64, self.target_y) << 16) + @as(i64, dy) * inv_fp;

            var dx: i32 = -max_dx;
            while (dx <= max_dx) : (dx += 1) {
                const px = self.lens_cx + dx;
                if (px < @as(i32, viewport.x) or px >= @min(cw, @as(i32, viewport.right()))) continue;
                const sx_fp: i64 = (@as(i64, self.target_x) << 16) + @as(i64, dx) * inv_fp;
                const luma = sampleLoupeSource(src, sx_fp, sy_fp, lut);
                const col = if (dst.format == .gray8)
                    ui_gfx.Color.fromGray8(luma)
                else
                    ui_gfx.Color.fromGray4(image_enhance.quantizeNearestGray4(luma));
                dst.setPixelUncheckedDirty(@intCast(px), @intCast(py), col);
            }
        }

        // Crisp double-ring AA bezel (white halo + black ink ring) for visibility over dark or white art.
        ui_gfx.strokeCircleAA(dst, self.lens_cx, self.lens_cy, r + 3, 3, ui_gfx.Color.white, ui_gfx.Color.black);
        ui_gfx.strokeCircleAA(dst, self.lens_cx, self.lens_cy, r + 1, 3, ui_gfx.Color.black, ui_gfx.Color.white);

        if (self.show_crosshair) {
            drawCrosshair(dst, self.lens_cx, self.lens_cy, @min(@divTrunc(r, 3), 24), 5);
        }

        // Subtle target indicator at fingertip target point when outside the lens circle.
        const tdx: i64 = @as(i64, self.target_x) - self.lens_cx;
        const tdy: i64 = @as(i64, self.target_y) - self.lens_cy;
        if (tdx * tdx + tdy * tdy > @as(i64, r + 6) * (r + 6)) {
            ui_gfx.strokeCircleAA(dst, self.target_x, self.target_y, 5, 2, ui_gfx.Color.black, ui_gfx.Color.white);
        }

        const bounds = self.lensBounds(viewport);
        self.dirty_rect = if (self.dirty_rect.isEmpty()) bounds else self.dirty_rect.unionWith(bounds);
        dst.markDirtyLocal(self.dirty_rect);
    }

    noinline fn renderSplitTop(
        self: *LoupeState,
        dst: *ui_gfx.Surface,
        src: LoupeSource,
        viewport: ui_gfx.Rect,
        lut: ?*const [256]u8,
    ) void {
        const lo = self.computeSplitLayout(viewport);
        if (lo.strip_rect.isEmpty()) return;

        // 1. Magnified split view strip (250-400%) centered on `(target_x, target_y)`.
        const mag: i32 = @max(@as(i32, self.mag_pct), 250);
        const inv_fp: i64 = @divTrunc(@as(i64, 100) << 16, mag);
        const vw = lo.view_rect.w;
        const vh = lo.view_rect.h;
        const half_w: i32 = @as(i32, vw / 2);
        const half_h: i32 = @as(i32, vh / 2);

        // When src == dst and target_y is inside view_rect, copy safely; normally target_y is below strip.
        for (0..vh) |dy_u| {
            const py: u16 = lo.view_rect.y +| @as(u16, @intCast(dy_u));
            const dy: i32 = @as(i32, @intCast(dy_u)) - half_h;
            const sy_fp: i64 = (@as(i64, self.target_y) << 16) + @as(i64, dy) * inv_fp;
            for (0..vw) |dx_u| {
                const px: u16 = lo.view_rect.x +| @as(u16, @intCast(dx_u));
                const dx: i32 = @as(i32, @intCast(dx_u)) - half_w;
                const sx_fp: i64 = (@as(i64, self.target_x) << 16) + @as(i64, dx) * inv_fp;
                const luma = sampleLoupeSource(src, sx_fp, sy_fp, lut);
                const col = if (dst.format == .gray8)
                    ui_gfx.Color.fromGray8(luma)
                else
                    ui_gfx.Color.fromGray4(image_enhance.quantizeNearestGray4(luma));
                dst.setPixelUncheckedDirty(px, py, col);
            }
        }

        if (self.show_crosshair and vw >= 24 and vh >= 24) {
            drawCrosshair(dst, @as(i32, lo.view_rect.x) + half_w, @as(i32, lo.view_rect.y) + half_h, 18, 4);
        }

        // 2. Top control bar with magnification step, lens mode switch, and close button.
        dst.fillRect(lo.bar_rect, ui_gfx.Color.paper_warm);
        dst.hline(lo.bar_rect.x, lo.bar_rect.bottom() -| 1, lo.bar_rect.w, ui_gfx.Color.black);
        dst.fillRect(ui_gfx.Rect.init(lo.strip_rect.x, lo.strip_rect.bottom() -| 3, lo.strip_rect.w, 3), ui_gfx.Color.black);

        const title_w = lo.btn_mag.x -| lo.bar_rect.x -| 12;
        if (title_w >= 48) {
            ui_gfx.drawTextAligned(
                dst,
                .sans_18,
                ui_gfx.Rect.init(lo.bar_rect.x +| 12, lo.bar_rect.y, title_w, lo.bar_rect.h),
                "Loupe",
                .left,
                ui_gfx.Color.black,
                ui_gfx.Color.paper_warm,
            );
        }
        var mag_buf: [8]u8 = undefined;
        const mag_lbl = formatMagLabel(self.mag_pct, &mag_buf);
        ui_gfx.drawPill(dst, lo.btn_mag, .sans_18, mag_lbl, false, ui_gfx.Color.black, ui_gfx.Color.white);
        ui_gfx.drawPill(dst, lo.btn_pin, .sans_18, "Lens", false, ui_gfx.Color.black, ui_gfx.Color.white);
        ui_gfx.drawPill(dst, lo.btn_close, .sans_18, "Close", true, ui_gfx.Color.black, ui_gfx.Color.white);

        // 3. Focus box on the lower page showing exact region magnified in the top strip.
        const box_w: u16 = @max(@as(u16, @intCast((@as(u32, vw) * 100) / @as(u32, @intCast(mag)))), 12);
        const box_h: u16 = @max(@as(u16, @intCast((@as(u32, vh) * 100) / @as(u32, @intCast(mag)))), 12);
        const bx = self.target_x -| (box_w / 2);
        const by = self.target_y -| (box_h / 2);
        const focus_rect = ui_gfx.Rect.init(bx, by, box_w, box_h).intersect(viewport);
        if (focus_rect.y >= lo.strip_rect.bottom() and !focus_rect.isEmpty()) {
            dst.strokeRect(focus_rect, 2, ui_gfx.Color.black);
            self.dirty_rect = lo.dirty_rect.unionWith(focus_rect);
        } else {
            self.dirty_rect = lo.dirty_rect;
        }
        dst.markDirtyLocal(self.dirty_rect);
    }
};

fn formatMagLabel(mag_pct: u16, out: *[8]u8) []const u8 {
    var w = ui_gfx.fmt.SliceWriter.init(out);
    w.writeUint(mag_pct);
    w.writeByte('%');
    return w.written();
}

fn clampCoord(val: u16, lo: u16, hi_excl: u16) u16 {
    if (hi_excl <= lo) return lo;
    return std.math.clamp(val, lo, hi_excl - 1);
}

fn drawCrosshair(dst: *ui_gfx.Surface, cx: i32, cy: i32, arm_len: i32, gap: i32) void {
    if (arm_len <= gap) return;
    const cw: i32 = dst.width();
    const ch: i32 = dst.height();
    // White backing + black center line for legibility on dark or light art.
    var d: i32 = gap;
    while (d <= arm_len) : (d += 1) {
        inline for (.{ .{ cx - d, cy }, .{ cx + d, cy }, .{ cx, cy - d }, .{ cx, cy + d } }) |pt| {
            const x = pt[0];
            const y = pt[1];
            if (x >= 0 and x < cw and y >= 0 and y < ch) {
                dst.setPixelUncheckedDirty(@intCast(x), @intCast(y), ui_gfx.Color.black);
            }
        }
    }
}

/// Samples a `LoupeSource` at 16.16 fixed-point screen coordinates `(sx_fp, sy_fp)`.
fn sampleLoupeSource(src: LoupeSource, sx_fp: i64, sy_fp: i64, lut: ?*const [256]u8) u8 {
    const raw: u8 = switch (src) {
        .gray8 => |g| blk: {
            if (g.width == 0 or g.height == 0 or g.page_rect.isEmpty()) break :blk 255;
            if (g.pixels.len < @as(usize, g.width) * @as(usize, g.height)) break :blk 255;
            const rel_x = sx_fp - (@as(i64, g.page_rect.x) << 16);
            const rel_y = sy_fp - (@as(i64, g.page_rect.y) << 16);
            const img_x_fp = @divTrunc(rel_x * @as(i64, g.width), @as(i64, g.page_rect.w));
            const img_y_fp = @divTrunc(rel_y * @as(i64, g.height), @as(i64, g.page_rect.h));
            if (img_x_fp < 0 or img_y_fp < 0) break :blk 255;
            const max_x_fp: i64 = @as(i64, g.width - 1) << 16;
            const max_y_fp: i64 = @as(i64, g.height - 1) << 16;
            if (img_x_fp > max_x_fp + 65535 or img_y_fp > max_y_fp + 65535) break :blk 255;
            const cx_fp = std.math.clamp(img_x_fp, 0, max_x_fp);
            const cy_fp = std.math.clamp(img_y_fp, 0, max_y_fp);
            const x0: usize = @intCast(cx_fp >> 16);
            const y0: usize = @intCast(cy_fp >> 16);
            const x1: usize = @min(x0 + 1, @as(usize, g.width) - 1);
            const y1: usize = @min(y0 + 1, @as(usize, g.height) - 1);
            const fx: u32 = @intCast((cx_fp >> 8) & 0xFF);
            const fy: u32 = @intCast((cy_fp >> 8) & 0xFF);
            const r0 = y0 * g.width;
            const r1 = y1 * g.width;
            const top = @as(u32, g.pixels[r0 + x0]) * (256 - fx) + @as(u32, g.pixels[r0 + x1]) * fx;
            const bot = @as(u32, g.pixels[r1 + x0]) * (256 - fx) + @as(u32, g.pixels[r1 + x1]) * fx;
            break :blk @intCast((top * (256 - fy) + bot * fy + 32768) >> 16);
        },
        .surface => |s| blk: {
            const x_i: i64 = (sx_fp + 32768) >> 16;
            const y_i: i64 = (sy_fp + 32768) >> 16;
            if (x_i < s.page_rect.x or y_i < s.page_rect.y or
                x_i >= s.page_rect.right() or y_i >= s.page_rect.bottom())
            {
                break :blk 255;
            }
            break :blk s.surf.getPixel(@intCast(x_i), @intCast(y_i)).toGray8();
        },
    };
    return if (lut) |t| t[raw] else raw;
}

test "LoupeState circle_lens offsets above fingertip and flips below near top edge" {
    const vp = ui_gfx.Rect.init(0, 0, 1072, 1448);
    var loupe = LoupeState.init();
    try std.testing.expect(!loupe.isActive());

    loupe.beginCircle(500, 700, vp);
    try std.testing.expectEqual(LoupeMode.circle_lens, loupe.mode);
    try std.testing.expectEqual(LoupeRefreshHint.du4_partial, loupe.refresh_hint);
    // Lens center must sit strictly above fingertip so fingertip never occludes target.
    try std.testing.expect(loupe.lens_cy + @as(i32, loupe.effectiveRadius(vp)) < @as(i32, loupe.target_y));

    // Dragging updates target and switches to fast partial DU hint.
    try std.testing.expect(loupe.updateDrag(520, 680, vp));
    try std.testing.expectEqual(LoupeRefreshHint.du_partial, loupe.refresh_hint);
    try std.testing.expectEqual(@as(u16, 520), loupe.target_x);

    // Near top edge: flips below fingertip cleanly inside viewport.
    loupe.beginCircle(500, 40, vp);
    try std.testing.expect(loupe.lens_cy > @as(i32, loupe.target_y));
    try std.testing.expect(loupe.lens_cy - @as(i32, loupe.effectiveRadius(vp)) >= 0);

    // Magnification cycles 200 -> 250 -> 300 -> 400 -> 200.
    loupe.setMagnification(200);
    try std.testing.expectEqual(@as(u16, 200), loupe.mag_pct);
    try std.testing.expectEqual(@as(u16, 250), loupe.cycleMagnification());
    try std.testing.expectEqual(@as(u16, 300), loupe.cycleMagnification());
    try std.testing.expectEqual(@as(u16, 400), loupe.cycleMagnification());
    try std.testing.expectEqual(@as(u16, 200), loupe.cycleMagnification());
}

test "LoupeState split_top hit-testing, 250-400% clamp, and dismiss GC16 restore" {
    const vp = ui_gfx.Rect.init(0, 0, 1072, 1448);
    var loupe = LoupeState.init();
    loupe.setMagnification(200);
    loupe.beginCircle(400, 800, vp);

    // 1-tap on lens body pins split_top at >= 250% zoom.
    const hit_lens = loupe.handleTap(@intCast(loupe.lens_cx), @intCast(loupe.lens_cy), vp);
    try std.testing.expectEqual(LoupeHit.lens_body, hit_lens);
    try std.testing.expectEqual(LoupeMode.split_top, loupe.mode);
    try std.testing.expect(loupe.mag_pct >= 250 and loupe.mag_pct <= 400);

    const lo = loupe.computeSplitLayout(vp);
    try std.testing.expectEqual(LoupeHit.btn_mag_cycle, loupe.handleTap(lo.btn_mag.x + 4, lo.btn_mag.y + 4, vp));
    try std.testing.expectEqual(@as(u16, 300), loupe.mag_pct);
    try std.testing.expectEqual(LoupeHit.btn_mag_cycle, loupe.handleTap(lo.btn_mag.x + 4, lo.btn_mag.y + 4, vp));
    try std.testing.expectEqual(@as(u16, 400), loupe.mag_pct);
    try std.testing.expectEqual(LoupeHit.btn_mag_cycle, loupe.handleTap(lo.btn_mag.x + 4, lo.btn_mag.y + 4, vp));
    try std.testing.expectEqual(@as(u16, 250), loupe.mag_pct);

    // Tapping page target re-aims split_top.
    try std.testing.expectEqual(LoupeHit.page_target, loupe.handleTap(700, 1000, vp));
    try std.testing.expectEqual(@as(u16, 700), loupe.target_x);
    try std.testing.expectEqual(@as(u16, 1000), loupe.target_y);

    // Tapping close dismisses with GC16 restore hint.
    try std.testing.expectEqual(LoupeHit.btn_close, loupe.handleTap(lo.btn_close.x + 4, lo.btn_close.y + 4, vp));
    try std.testing.expect(!loupe.isActive());
    try std.testing.expectEqual(LoupeRefreshHint.gc16_restore, loupe.refresh_hint);
}

test "LoupeState renders magnified gray8_scratch in circle_lens and split_top modes" {
    // 80x120 gray8 source with a crisp black square centered at (40, 90).
    var src_g8: [80 * 120]u8 = @splat(255);
    for (86..95) |y| {
        for (36..45) |x| src_g8[y * 80 + x] = 0;
    }
    var fb: [80 * 120 / 2]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(80, 120, &fb, .gray4);
    const vp = surf.bounds();

    var loupe = LoupeState{
        .lens_radius = 18,
        .finger_offset_y = 32,
        .split_strip_h = 44,
    };
    loupe.beginCircle(40, 90, vp);
    const src = LoupeSource{ .gray8 = .{ .pixels = &src_g8, .width = 80, .height = 120, .page_rect = vp } };
    try std.testing.expect(loupe.render(&surf, src, vp, null));
    try std.testing.expect(surf.has_dirty);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    // Center of circular lens (offset above target) must show the magnified black square!
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(@intCast(loupe.lens_cx), @intCast(loupe.lens_cy)).toGray4());

    // Split-top mode renders magnified target into top strip cleanly.
    loupe.pinSplitTop(40, 90, vp);
    try std.testing.expect(loupe.render(&surf, src, vp, null));
    const lo = loupe.computeSplitLayout(vp);
    const vx: u16 = lo.view_rect.x + lo.view_rect.w / 2;
    const vy: u16 = lo.view_rect.y + lo.view_rect.h / 2;
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(vx, vy).toGray4());
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}
