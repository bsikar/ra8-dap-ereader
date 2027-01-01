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
const image_enhance = @import("image_enhance.zig");

pub const min_idle_settle_ms: u32 = 350;
pub const max_idle_settle_ms: u32 = 500;
pub const default_idle_settle_ms: u32 = 420;
pub const default_gc16_every_screens: u8 = 5;
pub const default_overlap_pct: u8 = 15;
pub const max_overlap_pct: u8 = 40;
pub const default_snap_above_px: u16 = 180;
pub const default_snap_below_px: u16 = 60;

pub const LongstripRefreshMode = enum(u8) {
    none = 0,
    a2_pan = 1,
    du_fast = 2,
    gc4_settle = 3,
    gc16_full = 4,

    pub fn toReaderRefreshHint(self: LongstripRefreshMode) reader_mod.RefreshHint {
        return switch (self) {
            .none => .none,
            .a2_pan => .a2_pan,
            .du_fast => .du_fast,
            .gc4_settle, .gc16_full => .gc16_full,
        };
    }
};

pub const LongstripScrollConfig = struct {
    gc16_every_screens: u8 = default_gc16_every_screens,
    idle_settle_ms: u32 = default_idle_settle_ms,
    settle_mode: LongstripRefreshMode = .gc4_settle,
    overlap_pct: u8 = default_overlap_pct,
    a2_for_drag: bool = true,
    snap_to_gutter: bool = true,
    show_resume_hairline: bool = true,

    pub fn normalize(self: *LongstripScrollConfig) void {
        self.idle_settle_ms = std.math.clamp(self.idle_settle_ms, min_idle_settle_ms, max_idle_settle_ms);
        self.overlap_pct = @min(self.overlap_pct, max_overlap_pct);
        if (self.settle_mode != .gc4_settle and self.settle_mode != .gc16_full) {
            self.settle_mode = .gc4_settle;
        }
    }
};

pub const Gray8StripWindow = struct {
    pixels: []const u8,
    width: u16,
    height: u16,
    buf_global_y0: u64 = 0,
};

pub const ScrollStepResult = struct {
    global_y: u64 = 0,
    delta_px: i64 = 0,
    refresh: LongstripRefreshMode = .none,
    at_boundary: bool = false,
    snapped: bool = false,
    resume_hairline_y: ?u64 = null,
};

/// Long-strip scroll UX controller:
/// - Cumulative `scroll_distance_since_gc16_px` decoupled from CBZ slice seams
/// - 350-500 ms idle settle timer upgrading `.a2_pan`/`.du_fast` -> `.gc4_settle`/`.gc16_full`
/// - Whitespace/gutter-snap stepping (`[target_y - 180, target_y + 60]` lowest-variance scan)
/// - Configurable overlap percentage, resume hairline Y tracking, and finger-drag `dy` scrolling.
pub const LongstripScrollState = struct {
    global_y: u64 = 0,
    scroll_distance_since_gc16_px: u64 = 0,
    last_scroll_ms: u64 = 0,
    idle_settle_pending: bool = false,
    resume_hairline_global_y: ?u64 = null,
    config: LongstripScrollConfig = .{},

    pub fn init(cfg: LongstripScrollConfig) LongstripScrollState {
        var c = cfg;
        c.normalize();
        return .{ .config = c };
    }

    pub fn reset(self: *LongstripScrollState) void {
        self.global_y = 0;
        self.scroll_distance_since_gc16_px = 0;
        self.last_scroll_ms = 0;
        self.idle_settle_pending = false;
        self.resume_hairline_global_y = null;
    }

    pub fn setOverlapPct(self: *LongstripScrollState, pct: u8) void {
        self.config.overlap_pct = @min(pct, max_overlap_pct);
    }

    pub fn setIdleSettleMs(self: *LongstripScrollState, ms: u32) void {
        self.config.idle_settle_ms = std.math.clamp(ms, min_idle_settle_ms, max_idle_settle_ms);
    }

    pub fn setGc16EveryScreens(self: *LongstripScrollState, screens: u8) void {
        self.config.gc16_every_screens = screens;
    }

    /// Computes nominal single-tap step distance from `viewport_h` and configured `overlap_pct`.
    pub fn stepDistancePx(self: *const LongstripScrollState, viewport_h: u16) u32 {
        const vh: u32 = @max(@as(u32, viewport_h), 1);
        const keep_pct: u32 = 100 - @as(u32, @min(self.config.overlap_pct, max_overlap_pct));
        return @max((vh * keep_pct) / 100, 1);
    }

    /// Applies exact finger-drag `dy_px` micro-scrolling (`> 0` scrolls down, `< 0` scrolls up).
    pub fn scrollByDragDelta(
        self: *LongstripScrollState,
        dy_px: i32,
        total_h: u64,
        viewport_h: u16,
        now_ms: u64,
    ) ScrollStepResult {
        if (dy_px == 0) return .{ .global_y = self.global_y, .resume_hairline_y = self.resume_hairline_global_y };
        const max_y = VirtualStripLayout.maxGlobalScroll(total_h, viewport_h);
        const target_y: u64 = if (dy_px > 0)
            @min(self.global_y +| @as(u64, @intCast(dy_px)), max_y)
        else
            self.global_y -| @as(u64, @intCast(-@as(i64, dy_px)));
        return self.commitMove(target_y, viewport_h, now_ms, false, null);
    }

    /// Steps forward or backward by one configured viewport step with optional gutter-snap on `gray8`.
    pub fn stepScreen(
        self: *LongstripScrollState,
        forward: bool,
        total_h: u64,
        viewport_h: u16,
        now_ms: u64,
        gray8_opt: ?Gray8StripWindow,
    ) ScrollStepResult {
        const max_y = VirtualStripLayout.maxGlobalScroll(total_h, viewport_h);
        const step: u64 = self.stepDistancePx(viewport_h);
        const raw_target: u64 = if (forward)
            @min(self.global_y +| step, max_y)
        else
            self.global_y -| step;

        var final_target = raw_target;
        var snapped = false;
        if (self.config.snap_to_gutter and raw_target > 0 and raw_target < max_y) {
            if (gray8_opt) |win| {
                const cand = findCleanGutterSnapY(win, raw_target, default_snap_above_px, default_snap_below_px);
                const clamped = @min(cand, max_y);
                if (forward and clamped > self.global_y) {
                    snapped = (clamped != raw_target);
                    final_target = clamped;
                } else if (!forward and clamped < self.global_y) {
                    snapped = (clamped != raw_target);
                    final_target = clamped;
                }
            }
        }

        const hairline: ?u64 = if (self.config.show_resume_hairline and forward and final_target > self.global_y)
            self.global_y +| @as(u64, viewport_h)
        else
            null;
        return self.commitMove(final_target, viewport_h, now_ms, snapped, hairline);
    }

    fn commitMove(
        self: *LongstripScrollState,
        target_y: u64,
        viewport_h: u16,
        now_ms: u64,
        snapped: bool,
        hairline: ?u64,
    ) ScrollStepResult {
        if (target_y == self.global_y) {
            return .{
                .global_y = self.global_y,
                .delta_px = 0,
                .refresh = .none,
                .at_boundary = true,
                .snapped = false,
                .resume_hairline_y = self.resume_hairline_global_y,
            };
        }
        const delta_i64: i64 = @as(i64, @intCast(target_y)) - @as(i64, @intCast(self.global_y));
        const dist: u64 = if (target_y >= self.global_y) target_y - self.global_y else self.global_y - target_y;
        self.global_y = target_y;
        self.scroll_distance_since_gc16_px +|= dist;
        self.resume_hairline_global_y = hairline;

        const vh: u64 = @max(@as(u64, viewport_h), 1);
        const cadence: u64 = self.config.gc16_every_screens;
        const gc16_due = cadence > 0 and self.scroll_distance_since_gc16_px >= vh * cadence;

        if (gc16_due) {
            self.scroll_distance_since_gc16_px = 0;
            self.idle_settle_pending = false;
            self.last_scroll_ms = now_ms;
            return .{
                .global_y = self.global_y,
                .delta_px = delta_i64,
                .refresh = .gc16_full,
                .at_boundary = false,
                .snapped = snapped,
                .resume_hairline_y = self.resume_hairline_global_y,
            };
        }

        self.last_scroll_ms = now_ms;
        self.idle_settle_pending = true;
        return .{
            .global_y = self.global_y,
            .delta_px = delta_i64,
            .refresh = if (self.config.a2_for_drag) .a2_pan else .du_fast,
            .at_boundary = false,
            .snapped = snapped,
            .resume_hairline_y = self.resume_hairline_global_y,
        };
    }

    /// Polls the 350-500 ms idle settle timer; upgrades `.a2_pan`/`.du_fast` -> `.gc4_settle`/`.gc16_full`.
    pub fn pollIdleSettle(self: *LongstripScrollState, now_ms: u64) LongstripRefreshMode {
        if (!self.idle_settle_pending) return .none;
        const delay = std.math.clamp(self.config.idle_settle_ms, min_idle_settle_ms, max_idle_settle_ms);
        if (now_ms -| self.last_scroll_ms < delay) return .none;
        self.idle_settle_pending = false;
        const mode = if (self.config.settle_mode == .gc16_full) LongstripRefreshMode.gc16_full else LongstripRefreshMode.gc4_settle;
        if (mode == .gc16_full) self.scroll_distance_since_gc16_px = 0;
        return mode;
    }

    /// Returns absolute timestamp in ms when the idle settle timer should wake, or null if idle.
    pub fn nextWakeupMs(self: *const LongstripScrollState) ?u64 {
        if (!self.idle_settle_pending) return null;
        const delay = std.math.clamp(self.config.idle_settle_ms, min_idle_settle_ms, max_idle_settle_ms);
        return self.last_scroll_ms +| delay;
    }

    /// Maps `resume_hairline_global_y` to local screen Y inside `view_rect` if currently visible.
    pub fn resumeHairlineScreenY(self: *const LongstripScrollState, view_rect: ui_gfx.Rect) ?u16 {
        if (!self.config.show_resume_hairline or view_rect.isEmpty()) return null;
        const hy = self.resume_hairline_global_y orelse return null;
        if (hy <= self.global_y) return null;
        const rel = hy - self.global_y;
        if (rel >= view_rect.h) return null;
        return view_rect.y +| @as(u16, @intCast(rel));
    }
};

fn rowVarianceQ4(row: []const u8) u64 {
    if (row.len == 0) return 0;
    const step = @max(row.len / 64, 1);
    var sum: u64 = 0;
    var sum_sq: u64 = 0;
    var cnt: u64 = 0;
    var x: usize = 0;
    while (x < row.len) : (x += step) {
        const v: u64 = row[x];
        sum += v;
        sum_sq += v * v;
        cnt += 1;
    }
    if (cnt <= 1) return 0;
    const mean = sum / cnt;
    const avg_sq = sum_sq / cnt;
    return (avg_sq -| (mean * mean)) * 16;
}

/// Scans `[target_y - search_above_px, target_y + search_below_px]` in `win` for the
/// lowest-variance horizontal gutter row (works on both light and dark webtoons).
pub noinline fn findCleanGutterSnapY(
    win: Gray8StripWindow,
    target_y: u64,
    search_above_px: u16,
    search_below_px: u16,
) u64 {
    if (win.width == 0 or win.height == 0 or win.pixels.len < @as(usize, win.width) * @as(usize, win.height)) {
        return target_y;
    }
    const win_end: u64 = win.buf_global_y0 + @as(u64, win.height);
    const lo_g: u64 = @max(target_y -| @as(u64, search_above_px), win.buf_global_y0);
    const hi_g: u64 = @min(target_y +| @as(u64, search_below_px), win_end -| 1);
    if (lo_g > hi_g) return target_y;

    const w: usize = win.width;
    var best_y: u64 = target_y;
    var best_score: u64 = std.math.maxInt(u64);

    var gy: u64 = lo_g;
    while (gy <= hi_g) : (gy += 1) {
        const ly: usize = @intCast(gy - win.buf_global_y0);
        const r_cur = win.pixels[ly * w .. (ly + 1) * w];
        var v_score = rowVarianceQ4(r_cur) * 2;
        if (ly > 0) v_score +|= rowVarianceQ4(win.pixels[(ly - 1) * w .. ly * w]);
        if (ly + 1 < win.height) v_score +|= rowVarianceQ4(win.pixels[(ly + 1) * w .. (ly + 2) * w]);
        const dist: u64 = if (gy >= target_y) gy - target_y else target_y - gy;
        // Small distance tie-breaker keeps uniform regions pinned near nominal target_y.
        const total_score = v_score +| (dist * 4);
        if (total_score < best_score) {
            best_score = total_score;
            best_y = gy;
        }
    }
    return best_y;
}

/// Draws a subtle margin resume hairline at `screen_y` so the reader tracks where the last screen ended.
pub noinline fn drawResumeHairline(surf: *ui_gfx.Surface, view_rect: ui_gfx.Rect, screen_y: u16) void {
    if (view_rect.isEmpty() or screen_y < view_rect.y or screen_y >= view_rect.bottom()) return;
    const tick_w: u16 = @min(@as(u16, 18), view_rect.w / 6);
    if (tick_w == 0) return;
    surf.fillRect(ui_gfx.Rect.init(view_rect.x, screen_y, tick_w, 2), ui_gfx.Color.dark_gray);
    surf.fillRect(ui_gfx.Rect.init(view_rect.right() -| tick_w, screen_y, tick_w, 2), ui_gfx.Color.dark_gray);
}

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
    return compositeLongstripViewportEnhanced(
        cbz,
        hook,
        global_y,
        zoom,
        surf,
        rect,
        io_scratch,
        gray8_scratch,
        decode_scratch,
        dither,
        .{},
        null,
        last_err,
    );
}

pub noinline fn compositeLongstripViewportEnhanced(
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
    enhance: image_enhance.ImageEnhanceSettings,
    fs_error_buf: ?[]i16,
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
                .fs_error_buf = fs_error_buf,
                .enhance = enhance,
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

test "LongstripScrollState tracks cumulative GC16 cadence decoupled from seams, idle settle, and drag dy" {
    var st = LongstripScrollState.init(.{
        .gc16_every_screens = 2,
        .idle_settle_ms = 400,
        .settle_mode = .gc4_settle,
        .overlap_pct = 20,
    });
    const total_h: u64 = 10_000;
    const vh: u16 = 1000;

    // Small finger-drag micro-scrolls accumulate distance without forcing GC16 early.
    const r1 = st.scrollByDragDelta(350, total_h, vh, 1000);
    try std.testing.expectEqual(@as(u64, 350), r1.global_y);
    try std.testing.expectEqual(LongstripRefreshMode.a2_pan, r1.refresh);
    try std.testing.expectEqual(@as(u64, 350), st.scroll_distance_since_gc16_px);
    try std.testing.expectEqual(@as(?u64, 1400), st.nextWakeupMs());

    // Before 400 ms idle, settle does not fire.
    try std.testing.expectEqual(LongstripRefreshMode.none, st.pollIdleSettle(1350));
    // At 400 ms idle, settle upgrades .a2_pan -> .gc4_settle cleanly!
    try std.testing.expectEqual(LongstripRefreshMode.gc4_settle, st.pollIdleSettle(1400));
    try std.testing.expectEqual(@as(?u64, null), st.nextWakeupMs());

    // Crossing 2 full screens (2000 px) triggers .gc16_full and resets pixel counter!
    _ = st.scrollByDragDelta(900, total_h, vh, 2000);
    const r3 = st.scrollByDragDelta(800, total_h, vh, 2100);
    try std.testing.expectEqual(LongstripRefreshMode.gc16_full, r3.refresh);
    try std.testing.expectEqual(@as(u64, 0), st.scroll_distance_since_gc16_px);
}

test "findCleanGutterSnapY avoids speech bubble band and resume hairline maps into viewport" {
    // 64x320 strip: busy alternating speech-bubble content around y=180..250, clean white gutter at y=140..170.
    var g8: [64 * 320]u8 = undefined;
    for (0..320) |y| {
        const is_gutter = (y >= 140 and y <= 170);
        for (0..64) |x| {
            g8[y * 64 + x] = if (is_gutter) 255 else if (((x + y) & 1) == 0) 10 else 240;
        }
    }
    const win = Gray8StripWindow{ .pixels = &g8, .width = 64, .height = 320, .buf_global_y0 = 0 };
    // Nominal target_y = 210 sits inside the busy speech bubble; lowest-variance scan snaps to gutter [140..170]!
    const snapped = findCleanGutterSnapY(win, 210, default_snap_above_px, default_snap_below_px);
    try std.testing.expect(snapped >= 140 and snapped <= 170);

    var st = LongstripScrollState.init(.{ .overlap_pct = 20, .snap_to_gutter = true, .show_resume_hairline = true });
    const res = st.stepScreen(true, 1000, 260, 500, win);
    try std.testing.expect(res.snapped);
    try std.testing.expect(res.global_y >= 140 and res.global_y <= 170);
    try std.testing.expectEqual(@as(?u64, 260), res.resume_hairline_y);

    const view = ui_gfx.Rect.init(0, 0, 64, 260);
    const hy = st.resumeHairlineScreenY(view) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, @intCast(260 - res.global_y)), hy);
    var fb: [64 * 260 / 2]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(64, 260, &fb, .gray4);
    drawResumeHairline(&surf, view, hy);
    try std.testing.expect(surf.getPixel(2, hy).toGray4() < 15);
}
