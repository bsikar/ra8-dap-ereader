//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! First-party rear RPi Cam 3 (Sony IMX708 @ 0x1A + DW9807 VCM AF @ 0x0C +
//! TPS61052 @ 0x33) point-and-shoot Camera application controller combining
//! live grayscale E-Ink viewfinder, autofocus, EV/flash controls, SD capture
//! save, gallery browse/delete, and guaranteed safe rail shutdown on exit.

const std = @import("std");
const sensor = @import("sensor.zig");
const gallery = @import("gallery.zig");

pub const Screen = enum(u8) {
    viewfinder,
    gallery,
};

pub const StatusNotice = enum(u8) {
    none,
    saved_ok,
    sd_not_mounted,
    storage_full,
    gallery_full,
    flash_thermal_locked,
    camera_thermal_shutdown,
    photo_deleted,
};

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    ultra_a2,
    quality_gc16,
};

pub const Action = union(enum) {
    open_viewfinder,
    open_gallery,
    shutter_press: u64,
    tap_focus: struct { x_pct: u8, y_pct: u8 },
    af_complete: struct { locked: bool, score: u16, dac_code: u10 = 512 },
    ev_up,
    ev_down,
    cycle_flash_mode,
    cycle_preview_mode,
    set_mono_filter: sensor.MonoFilter,
    cycle_mono_filter,
    set_resolution: sensor.CaptureResolution,
    gallery_next,
    gallery_prev,
    gallery_request_delete,
    gallery_confirm_delete,
    gallery_cancel_delete,
    update_thermal: sensor.ThermalStatus,
    update_storage: gallery.StorageStatus,
    exit_camera,
};

pub const PreviewSource = enum(u8) {
    buffer,
    synthetic,
};

/// Pure-integer native-resolution procedural Leica-monochrome alpine + sunlit
/// lakeside pavilion synthesizer shared by `CameraApp.synthesizePreviewFrame`
/// (`160x120` histogram buffer) and `Renderer.drawPreviewFrame` (`1:1` display
/// pixels in `64x16` tiles, zero extra SRAM/SDRAM).
pub const Scene = struct {
    pub const tile_w: usize = 64;
    pub const tile_h: usize = 16;

    pub const FrameParams = struct {
        w: u16,
        h: u16,
        x_denom: i32,
        h16: i32,
        sun_cx: i32,
        sun_cy: i32,
        sun_r: i32,
        halo_r: i32,
        pav_x0: i32,
        pav_x1: i32,
        pav_y0: i32,
        pav_y1: i32,
        pav_w: i32,
        pav_h: i32,
        wall_x0: i32,
        wall_x1: i32,
        corner_x: i32,
        roof_bot: i32,
        soffit_bot: i32,
        deck_top: i32,
        deck_bot: i32,
        win_y0: i32,
        win_y1: i32,
        refl_bot: i32,

        pub fn init(w: u16, h: u16) FrameParams {
            const wi: i32 = w;
            const hi: i32 = h;
            const min_dim: i32 = @min(wi, hi);
            const sun_r: i32 = @max(@divTrunc(min_dim * 5, 112), 3);

            const pav_x0: i32 = @divTrunc(wi * 880, 4096);
            const pav_x1: i32 = @divTrunc(wi * 2020, 4096);
            const pav_y0: i32 = @divTrunc(hi * 2240, 4096);
            const pav_y1: i32 = @divTrunc(hi * 2920, 4096);
            const pav_w: i32 = @max(pav_x1 - pav_x0, 1);
            const pav_h: i32 = @max(pav_y1 - pav_y0, 1);
            const overhang: i32 = @max(@divTrunc(pav_w, 22), 1);
            const wall_x0: i32 = pav_x0 + overhang;
            const wall_x1: i32 = @max(pav_x1 - overhang, wall_x0 + 1);
            const roof_bot: i32 = pav_y0 + @max(@divTrunc(pav_h, 11), 2);
            const deck_top: i32 = @max(pav_y1 - @max(@divTrunc(pav_h, 8), 2), roof_bot + 1);
            const wall_h: i32 = @max(deck_top - roof_bot, 1);

            const sun_u: i32 = if (w >= 260 and w < 640) 1580 else 2160;
            return .{
                .w = w,
                .h = h,
                .x_denom = @max(wi - 1, 1),
                .h16 = @min(hi * 16, 65520),
                .sun_cx = @divTrunc(wi * sun_u, 4096),
                .sun_cy = @divTrunc(hi * 840, 4096),
                .sun_r = sun_r,
                .halo_r = sun_r * 4,
                .pav_x0 = pav_x0,
                .pav_x1 = pav_x1,
                .pav_y0 = pav_y0,
                .pav_y1 = pav_y1,
                .pav_w = pav_w,
                .pav_h = pav_h,
                .wall_x0 = wall_x0,
                .wall_x1 = wall_x1,
                .corner_x = wall_x0 + @divTrunc((wall_x1 - wall_x0) * 62, 100),
                .roof_bot = roof_bot,
                .soffit_bot = roof_bot + @max(@divTrunc(pav_h, 48), 1),
                .deck_top = deck_top,
                .deck_bot = @min(deck_top + @max(@divTrunc(pav_h, 18), 1), pav_y1),
                .win_y0 = roof_bot + @divTrunc(wall_h * 22, 100),
                .win_y1 = roof_bot + @divTrunc(wall_h * 74, 100),
                .refl_bot = pav_y1 + @divTrunc(pav_h * 62, 100),
            };
        }
    };

    pub const ColumnStrip = struct {
        far_y16: [tile_w]u16 = @splat(0),
        mid_y16: [tile_w]u16 = @splat(0),
        tree_y16: [tile_w]u16 = @splat(0),
        shore_y16: [tile_w]u16 = @splat(0),
        far_shade: [tile_w]i8 = @splat(0),
        mid_shade: [tile_w]i8 = @splat(0),
    };

    pub fn prepareStrip(p: *const FrameParams, x0: u16, count: usize, strip: *ColumnStrip) void {
        const lim = @min(count, tile_w);
        for (0..lim) |i| {
            const x: i32 = @as(i32, x0) + @as(i32, @intCast(i));
            const u: i32 = @divTrunc(x * 4096, p.x_denom);
            const u_lo: i32 = @max(u - 36, 0);
            const u_hi: i32 = @min(u + 36, 4096);

            const far_v = ridgeFarV(u);
            const far_dv = ridgeFarBaseV(u_hi) - ridgeFarBaseV(u_lo);
            const mid_v = ridgeMidV(u);
            const mid_dv = ridgeMidBaseV(u_hi) - ridgeMidBaseV(u_lo);
            const shore_v = shoreLineV(u);
            const tree_v = treelineV(u, shore_v);

            strip.far_y16[i] = vToY16(far_v, p.h16);
            strip.mid_y16[i] = vToY16(mid_v, p.h16);
            strip.tree_y16[i] = vToY16(tree_v, p.h16);
            strip.shore_y16[i] = vToY16(shore_v, p.h16);

            // Sun sits at u = 2160: smooth base slopes descending toward the sun catch light (zero vertical crag striping).
            const sun_dir: i32 = if (u < 2160) 1 else -1;
            strip.far_shade[i] = @intCast(std.math.clamp(@divTrunc(far_dv * sun_dir * 3, 14), -18, 22));
            strip.mid_shade[i] = @intCast(std.math.clamp(@divTrunc(mid_dv * sun_dir * 5, 11), -28, 32));
        }
    }

    pub fn renderTile(
        p: *const FrameParams,
        strip: *const ColumnStrip,
        x0: u16,
        y0: u16,
        tw: u16,
        th: u16,
        lut: ?*const [256]u8,
        out: []u8,
    ) void {
        const sun_r16: i32 = p.sun_r * 16;
        const halo_r16: i32 = p.halo_r * 16;
        const halo_span16: i32 = @max(halo_r16 - sun_r16, 16);
        const ripple_scale: i32 = @max(@divTrunc(@as(i32, p.h), 18), 8);

        var dy: u16 = 0;
        while (dy < th) : (dy += 1) {
            const y: i32 = @as(i32, y0) + dy;
            const y16: i32 = y * 16;
            const row_off: usize = @as(usize, dy) * tw;
            const sun_dy: i32 = y - p.sun_cy;
            const in_sun_y = @abs(sun_dy) <= @as(u32, @intCast(p.halo_r));
            const v_row: i32 = @divTrunc(y * 4096, @max(@as(i32, p.h) - 1, 1));
            const in_pav_y = y >= p.pav_y0 and y <= p.pav_y1;
            const in_refl_y = y > p.pav_y1 and y <= p.refl_bot;

            var dx: u16 = 0;
            while (dx < tw) : (dx += 1) {
                const x: i32 = @as(i32, x0) + dx;
                const far16: i32 = strip.far_y16[dx];
                const mid16: i32 = strip.mid_y16[dx];
                const tree16: i32 = strip.tree_y16[dx];
                const shore16: i32 = strip.shore_y16[dx];

                var luma: i32 = 0;

                // Fast layer branching: only evaluate layers visible at (x, y).
                if (y16 < far16 + 16) {
                    const far_px = @max(far16 >> 4, 16);
                    var sky: i32 = 128 + @divTrunc(y * 84, far_px);
                    // Subtle high-altitude cirrus bands in upper-left sky.
                    if (v_row >= 320 and v_row <= 1120) {
                        const u_col: i32 = @divTrunc(x * 4096, p.x_denom);
                        const c1_dy: i32 = @intCast(@abs(v_row - 520));
                        if (c1_dy < 170) {
                            const cw1 = smoothBump(u_col, 1140, 960, 18);
                            sky += @divTrunc(cw1 * (170 - c1_dy), 170);
                        }
                        const c2_dy: i32 = @intCast(@abs(v_row - 900));
                        if (c2_dy < 140) {
                            const cw2 = smoothBump(u_col, 640, 680, 14);
                            sky += @divTrunc(cw2 * (140 - c2_dy), 140);
                        }
                    }
                    // Aspect-true circular sun disc + crisp limb + soft radial halation.
                    if (in_sun_y) {
                        const sun_dx: i32 = x - p.sun_cx;
                        if (@abs(sun_dx) <= @as(u32, @intCast(p.halo_r))) {
                            const dx16: i64 = @as(i64, sun_dx) * 16;
                            const dy16: i64 = @as(i64, sun_dy) * 16;
                            const dist16: i32 = @intCast(std.math.sqrt(@as(u64, @intCast(dx16 * dx16 + dy16 * dy16))));
                            if (dist16 <= sun_r16 - 16) {
                                sky = 255;
                            } else if (dist16 < sun_r16 + 24) {
                                const t = dist16 - (sun_r16 - 16);
                                const limb = 255 - @divTrunc(t * 42, 40);
                                sky = @max(sky, limb);
                            } else if (dist16 < halo_r16) {
                                const falloff: i64 = halo_r16 - dist16;
                                const glow: i32 = @intCast(@divTrunc(falloff * falloff * 38, @as(i64, halo_span16) * halo_span16));
                                sky += glow;
                            }
                        }
                    }
                    luma = std.math.clamp(sky, 0, 255);
                }

                if (y16 >= far16 - 16 and y16 < mid16 + 16) {
                    const far_depth: i32 = @max(y16 - far16, 0);
                    const far_span: i32 = @max(mid16 - far16, 16);
                    const f_shade: i32 = @divTrunc(@as(i32, strip.far_shade[dx]) * (far_span * 2 - far_depth), far_span * 2);
                    var far_l: i32 = 122 + @divTrunc(far_depth * 56, far_span) + f_shade;
                    if (far_depth < 36 and f_shade > 4) {
                        far_l += @divTrunc((36 - far_depth) * 16, 36);
                    }
                    far_l = std.math.clamp(far_l, 0, 255);
                    luma = blendLayer(luma, far_l, y16 - far16, 16);
                }

                if (y16 >= mid16 - 14 and y16 < tree16 + 14) {
                    const mid_depth: i32 = @max(y16 - mid16, 0);
                    const mid_span: i32 = @max(shore16 - mid16, 16);
                    const shade: i32 = @divTrunc(@as(i32, strip.mid_shade[dx]) * (mid_span * 3 - mid_depth * 2), mid_span * 3);
                    var mid_l: i32 = 68 + @divTrunc(mid_depth * 36, mid_span) + shade;
                    // Crisp sunlit granite rim highlight on sun-facing crests.
                    if (mid_depth < 32 and shade > 8) {
                        mid_l += @divTrunc((32 - mid_depth) * 22, 32);
                    }
                    mid_l = std.math.clamp(mid_l, 0, 255);
                    luma = blendLayer(luma, mid_l, y16 - mid16, 14);
                }

                if (y16 >= tree16 - 12 and y16 < shore16 + 12 and tree16 < shore16) {
                    const tree_depth: i32 = @max(y16 - tree16, 0);
                    const tree_span: i32 = @max(shore16 - tree16, 16);
                    const tree_l: i32 = std.math.clamp(38 + @divTrunc(tree_depth * 14, tree_span), 0, 255);
                    luma = blendLayer(luma, tree_l, y16 - tree16, 12);
                }

                if (y16 >= shore16 - 12) {
                    const dy_w: i32 = @max(y16 - shore16, 0);
                    const dy_px: i32 = dy_w >> 4;
                    const w_span: i32 = @max(p.h16 - shore16, 16);
                    var lake_l: i32 = 162 - @divTrunc(dy_w * 78, w_span);

                    // Dark treeline reflection band directly below shoreline.
                    const bank_h16 = @max(@divTrunc(p.h16, 22), 32);
                    if (dy_w < bank_h16) {
                        lake_l -= @divTrunc((bank_h16 - dy_w) * 34, bank_h16);
                    }

                    // Organic horizontal water ripples + silver solar shimmer column.
                    const sun_dx: i32 = @intCast(@abs(x - p.sun_cx));
                    const refl_w: i32 = p.sun_r + @divTrunc(dy_px * 3, 10);
                    const w_idx = @divTrunc(dy_px * 11, ripple_scale);
                    const r1 = triWave(dy_px * 3 + (x >> 4) + w_idx, 15);
                    const r2 = triWave(dy_px * 2 - (x >> 5), 23);
                    const ripple: i32 = (r1 * 2 + r2) >> 2; // 0..191
                    if (sun_dx < refl_w and refl_w > 0) {
                        const num: i64 = refl_w - sun_dx;
                        const base_glint: i32 = @intCast(@divTrunc(num * num * 86, @as(i64, refl_w) * refl_w));
                        lake_l += @divTrunc(base_glint * (96 + ripple), 220);
                    } else {
                        lake_l += @divTrunc(ripple - 96, 14);
                    }

                    // Soft rippled inverted reflection of architectural pavilion on calm water.
                    if (in_refl_y and x >= p.pav_x0 and x <= p.pav_x1) {
                        const fade = y - p.pav_y1;
                        const refl_span = @max(p.refl_bot - p.pav_y1, 1);
                        const jit: i32 = @divTrunc((triWave(y, 18) - 128) * @max(@divTrunc(p.pav_w, 120), 1), 128);
                        const rx = x + jit;
                        if (rx >= p.wall_x0 and rx <= p.wall_x1) {
                            var refl_tone: i32 = if (rx < p.corner_x) 186 else 92;
                            if (fade * 5 > refl_span * 2 and fade * 5 < refl_span * 4) {
                                refl_tone = 48;
                            } else if (fade * 5 >= refl_span * 4) {
                                refl_tone = 40;
                            }
                            const edge_d = @min(rx - p.wall_x0, p.wall_x1 - rx);
                            const edge_w = @min(edge_d + 1, 4);
                            const weight = @divTrunc((refl_span - fade) * edge_w, 4);
                            lake_l = @divTrunc(refl_tone * weight * 3 + lake_l * (refl_span * 4 - weight * 3), refl_span * 4);
                        }
                    }

                    lake_l = std.math.clamp(lake_l, 0, 255);
                    luma = blendLayer(luma, lake_l, y16 - shore16, 12);
                }

                // Native-pixel modernist lakeside pavilion (crisp architectural AF target).
                if (in_pav_y and x >= p.pav_x0 and x <= p.pav_x1) {
                    if (evalPavilion(p, x, y)) |pav_l| {
                        luma = pav_l;
                    }
                }

                const raw: u8 = @intCast(std.math.clamp(luma, 0, 255));
                out[row_off + dx] = if (lut) |tbl| tbl[raw] else raw;
            }
        }
    }

    fn evalPavilion(p: *const FrameParams, x: i32, y: i32) ?i32 {
        // 1. Cantilevered flat architectural roof slab
        if (y <= p.roof_bot) {
            const coping_h: i32 = @max(@divTrunc(p.roof_bot - p.pav_y0, 5), 1);
            if (y < p.pav_y0 + coping_h) return 204;
            if (y == p.roof_bot) return 17;
            return 34;
        }

        // Everything below roof is recessed inside wall_x0..wall_x1 (true overhang!)
        if (x < p.wall_x0 or x > p.wall_x1) return null;

        // 2. Main concrete facade + shaded return wall + panoramic mullioned windows
        if (y <= p.deck_top) {
            const wall_h = @max(p.deck_top - p.roof_bot, 1);
            const rel_y = y - p.roof_bot;
            const frame_t: i32 = @max(@divTrunc(p.pav_w, 110), 1);
            const bay_pad: i32 = @max(@divTrunc(p.pav_w, 20), 2);
            const front_x0 = p.wall_x0 + bay_pad;
            const front_x1 = p.corner_x - bay_pad;
            const side_x0 = p.corner_x + @max(@divTrunc(bay_pad * 3, 4), 1);
            const side_x1 = p.wall_x1 - @max(@divTrunc(bay_pad * 3, 4), 1);

            // Panoramic windows with crisp mullions and subtle diagonal sky reflection
            if (y >= p.win_y0 and y <= p.win_y1) {
                const in_front = front_x1 > front_x0 + frame_t * 3 and x >= front_x0 and x <= front_x1;
                const in_side = side_x1 > side_x0 + frame_t * 2 and x >= side_x0 and x <= side_x1;
                if (in_front or in_side) {
                    const bx0 = if (in_front) front_x0 else side_x0;
                    const bx1 = if (in_front) front_x1 else side_x1;
                    const bw = @max(bx1 - bx0, 1);
                    if (y == p.win_y1) return if (in_front) 238 else 136; // bright stone sill
                    if (y < p.win_y0 + frame_t or x < bx0 + frame_t or x > bx1 - frame_t) return 34;

                    // Crisp architectural mullions dividing glass bays
                    const mull_w: i32 = @max(@divTrunc(p.pav_w, 96), 1);
                    if (in_front) {
                        const m1 = bx0 + @divTrunc(bw, 3);
                        const m2 = bx0 + @divTrunc(bw * 2, 3);
                        if (@abs(x - m1) <= @as(u32, @intCast(mull_w)) or @abs(x - m2) <= @as(u32, @intCast(mull_w))) {
                            return if (x == m1 - mull_w or x == m2 - mull_w) 221 else 153;
                        }
                    } else {
                        const ms = bx0 + @divTrunc(bw, 2);
                        if (@abs(x - ms) <= @as(u32, @intCast(mull_w))) return 102;
                    }

                    // Deep interior gallery glass with crisp diagonal architectural sky glint
                    const diag = (x - bx0) + (y - p.win_y0) * 2;
                    const band_a = @divTrunc(bw * 3, 10);
                    const band_b = @divTrunc(bw * 11, 20);
                    if (diag >= band_a and diag <= band_a + @max(@divTrunc(bw, 10), 2)) return 88;
                    if (diag >= band_b and diag <= band_b + @max(@divTrunc(bw, 18), 1)) return 68;
                    return 26;
                }
            }

            // Crisp architectural edges & corner reveal
            if (x < p.wall_x0 + frame_t or x > p.wall_x1 - frame_t or
                (x >= p.corner_x and x < p.corner_x + frame_t))
            {
                return 51;
            }

            var wall_l: i32 = if (x < p.corner_x)
                238 - @divTrunc(rel_y * 22, wall_h)
            else
                119 - @divTrunc(rel_y * 18, wall_h);

            // Subtle architectural concrete board-form panel joints on sunlit facade
            const panel_step = @max(@divTrunc(p.corner_x - p.wall_x0, 4), 12);
            if (x < p.corner_x and @rem(x - p.wall_x0, panel_step) == 0) {
                wall_l -= 18;
            }

            // Sharp dark overhang soffit shadow beneath cantilevered roof
            if (y <= p.soffit_bot) {
                wall_l = @max(wall_l - 110, 34);
            }
            return std.math.clamp(wall_l, 0, 255);
        }

        // 3. Cantilevered lakeside stone terrace slab
        if (y <= p.deck_bot) {
            if (y == p.deck_bot) return 34;
            return if (x < p.corner_x) 204 else 136;
        }

        // 4. Four slender architectural piloti piers descending into the lake
        const pier_w: i32 = @max(@divTrunc(p.pav_w, 44), 1);
        const span = @max(p.wall_x1 - p.wall_x0, 4);
        const inset = @max(@divTrunc(span, 12), 1);
        const usable = @max(span - inset * 2, 3);
        inline for (0..4) |idx| {
            const cx = p.wall_x0 + inset + @divTrunc(usable * @as(i32, @intCast(idx)), 3);
            if (x >= cx - pier_w and x <= cx + pier_w) {
                return if (x == cx - pier_w) 153 else 51;
            }
        }
        return null;
    }

    fn vToY16(v: i32, h16: i32) u16 {
        const scaled: i32 = @divTrunc(v * h16, 4096);
        return @intCast(std.math.clamp(scaled, 0, 65520));
    }

    fn blendLayer(below: i32, above: i32, delta16: i32, feather16: i32) i32 {
        if (delta16 <= -feather16) return below;
        if (delta16 >= feather16) return above;
        const alpha: i32 = delta16 + feather16;
        const span: i32 = feather16 * 2;
        return @divTrunc(below * (span - alpha) + above * alpha, span);
    }

    fn triWave(v: i32, period: i32) i32 {
        const p2 = @max(period * 2, 2);
        var m = @rem(v, p2);
        if (m < 0) m += p2;
        const t = if (m < period) m else p2 - m;
        return @divTrunc(t * 256, @max(period, 1));
    }

    fn smoothBump(u: i32, center: i32, half_w: i32, height: i32) i32 {
        const d: i32 = @intCast(@abs(u - center));
        if (d >= half_w or half_w <= 0) return 0;
        const num: i64 = @as(i64, half_w) * half_w - @as(i64, d) * d;
        const den: i64 = @as(i64, half_w) * half_w;
        const q: i64 = @divTrunc(num * 256, den);
        return @intCast(@divTrunc(@as(i64, height) * q * q, 65536));
    }

    /// Conic-shouldered alpine peak profile (crisp summit ridge, natural flanks).
    fn alpinePeak(u: i32, center: i32, half_w: i32, height: i32) i32 {
        const d: i32 = @intCast(@abs(u - center));
        if (d >= half_w or half_w <= 0) return 0;
        const t: i64 = @divTrunc(@as(i64, half_w - d) * 256, half_w);
        const profile: i64 = (t * (t * 3 + 256)) >> 10;
        return @intCast((@as(i64, height) * profile) >> 8);
    }

    fn ridgeFarPeak(u: i32) i32 {
        const p1 = alpinePeak(u, 740, 1380, 880);
        const p1b = alpinePeak(u, 1280, 560, 460);
        const p2 = alpinePeak(u, 3140, 1520, 1020);
        const p2b = alpinePeak(u, 2460, 680, 460);
        const p3 = alpinePeak(u, 3980, 920, 680);
        return @max(@max(@max(p1, p1b), @max(p2, p2b)), p3);
    }

    fn ridgeFarBaseV(u: i32) i32 {
        return std.math.clamp(2090 - ridgeFarPeak(u), 960, 2140);
    }

    fn ridgeFarV(u: i32) i32 {
        const peak = ridgeFarPeak(u);
        const crag = if (peak > 80)
            @divTrunc((triWave(u, 118) * 32 + triWave(u + 41, 57) * 18) * @min(peak, 400), 400 * 256)
        else
            0;
        return std.math.clamp(2090 - peak - crag, 960, 2140);
    }

    fn ridgeMidPeak(u: i32) i32 {
        const p1 = alpinePeak(u, 220, 1260, 880);
        const p2 = alpinePeak(u, 1660, 1320, 740);
        const p2b = alpinePeak(u, 2120, 600, 440);
        const p3 = alpinePeak(u, 3720, 1380, 920);
        return @max(@max(p1, @max(p2, p2b)), p3);
    }

    fn ridgeMidBaseV(u: i32) i32 {
        return std.math.clamp(2600 - ridgeMidPeak(u), 1520, 2640);
    }

    fn ridgeMidV(u: i32) i32 {
        const peak = ridgeMidPeak(u);
        const crag = if (peak > 60)
            @divTrunc((triWave(u + 19, 94) * 28 + triWave(u, 43) * 14) * @min(peak, 360), 360 * 256)
        else
            0;
        return std.math.clamp(2600 - peak - crag, 1520, 2640);
    }

    fn shoreLineV(u: i32) i32 {
        return 2870 + smoothBump(u, 1520, 1800, 110);
    }

    fn treelineV(u: i32, shore_v: i32) i32 {
        // Clear conifer band around architectural pavilion stone plinth (u in 850..2060).
        if (u >= 860 and u <= 2040) return shore_v;
        var taper: i32 = 256;
        if (u >= 740 and u < 860) {
            taper = @divTrunc((860 - u) * 256, 120);
        } else if (u > 2040 and u <= 2160) {
            taper = @divTrunc((u - 2040) * 256, 120);
        }
        const canopy = 64 + ((triWave(u, 370) * 74) >> 8);
        const spires = (triWave(u, 29) * 58 + triWave(u + 13, 47) * 44) >> 8;
        const tree_h = ((canopy + spires) * taper) >> 8;
        return @max(shore_v - tree_h, 2400);
    }
};

pub const CameraApp = struct {
    pub const app_id: []const u8 = "camera";
    pub const app_title: []const u8 = "Camera";
    pub const preview_w: u16 = 160;
    pub const preview_h: u16 = 120;

    screen: Screen = .viewfinder,
    sensor_ctrl: sensor.SensorController = sensor.SensorController.init(),
    gal: gallery.Gallery = gallery.Gallery.init(),
    notice: StatusNotice = .none,
    dirty_refresh: RefreshHint = .quality_gc16,
    exit_requested: bool = false,
    active: bool = false,
    preview_luma: [preview_w * preview_h]u8 = @splat(0),
    has_preview: bool = false,
    preview_source: PreviewSource = .buffer,

    pub fn init() CameraApp {
        return .{};
    }

    pub fn onEnter(self: *CameraApp) void {
        self.active = true;
        self.exit_requested = false;
        self.screen = .viewfinder;
        self.sensor_ctrl.powerUp() catch {
            self.notice = .camera_thermal_shutdown;
        };
        if (!self.has_preview) {
            self.synthesizePreviewFrame();
        }
        self.dirty_refresh = .quality_gc16;
    }

    /// Copies a live grayscale sensor preview frame into the bounded preview buffer.
    pub fn setPreviewFrame(self: *CameraApp, src: []const u8) void {
        const n = @min(src.len, self.preview_luma.len);
        @memcpy(self.preview_luma[0..n], src[0..n]);
        self.has_preview = (n == self.preview_luma.len);
        self.preview_source = .buffer;
        self.dirty_refresh = .fast_du;
    }

    /// Synthesizes the Leica-monochrome alpine + sunlit pavilion preview scene
    /// into `preview_luma` (`160x120`) using the exact shared `Scene` evaluator
    /// used at native display resolution, keeping the live 32-bin histogram
    /// 100% consistent with the rendered viewfinder.
    pub fn synthesizePreviewFrame(self: *CameraApp) void {
        const params = Scene.FrameParams.init(preview_w, preview_h);
        var strip = Scene.ColumnStrip{};
        var tile_buf: [Scene.tile_w * Scene.tile_h]u8 = undefined;

        var bx: u16 = 0;
        while (bx < preview_w) : (bx += Scene.tile_w) {
            const tw: u16 = @min(@as(u16, Scene.tile_w), preview_w - bx);
            Scene.prepareStrip(&params, bx, tw, &strip);

            var by: u16 = 0;
            while (by < preview_h) : (by += Scene.tile_h) {
                const th: u16 = @min(@as(u16, Scene.tile_h), preview_h - by);
                Scene.renderTile(&params, &strip, bx, by, tw, th, null, &tile_buf);
                var row: u16 = 0;
                while (row < th) : (row += 1) {
                    const dst_off: usize = @as(usize, by + row) * preview_w + bx;
                    const src_off: usize = @as(usize, row) * tw;
                    @memcpy(self.preview_luma[dst_off .. dst_off + tw], tile_buf[src_off .. src_off + tw]);
                }
            }
        }
        self.has_preview = true;
        self.preview_source = .synthetic;
    }

    /// Always cuts flash and powers down IMX708/DW9807 rails safely when backgrounded.
    pub fn onSuspend(self: *CameraApp) void {
        self.active = false;
        self.sensor_ctrl.safeShutdown();
    }

    pub fn onResume(self: *CameraApp) void {
        self.active = true;
        if (self.screen == .viewfinder) {
            self.sensor_ctrl.powerUp() catch {
                self.notice = .camera_thermal_shutdown;
            };
        }
        self.dirty_refresh = .quality_gc16;
    }

    pub fn deinit(self: *CameraApp) void {
        self.sensor_ctrl.safeShutdown();
        self.active = false;
    }

    pub fn handleAction(self: *CameraApp, action: Action) void {
        switch (action) {
            .open_viewfinder => {
                self.screen = .viewfinder;
                self.gal.cancelDelete();
                self.sensor_ctrl.powerUp() catch {
                    self.notice = .camera_thermal_shutdown;
                };
                self.dirty_refresh = .quality_gc16;
            },
            .open_gallery => {
                // Power down sensor rails while browsing saved photos to save power & heat.
                self.sensor_ctrl.safeShutdown();
                self.screen = .gallery;
                self.dirty_refresh = .quality_gc16;
            },
            .shutter_press => |timestamp_s| {
                if (self.screen != .viewfinder) return;
                if (!self.sensor_ctrl.beginCapture()) {
                    if (!self.sensor_ctrl.thermal.allowsCamera()) {
                        self.notice = .camera_thermal_shutdown;
                    }
                    return;
                }
                const flash_used = self.sensor_ctrl.flash.strobe_active or self.sensor_ctrl.flash.torch_active;
                const saved = self.gal.saveCapture(
                    self.sensor_ctrl.resolution,
                    self.sensor_ctrl.ev_thirds,
                    flash_used,
                    timestamp_s,
                );
                self.sensor_ctrl.finishCaptureToPreview();
                if (saved) |_| {
                    self.notice = .saved_ok;
                } else |err| {
                    self.notice = switch (err) {
                        error.SdNotMounted => .sd_not_mounted,
                        error.StorageFull => .storage_full,
                        error.GalleryFull => .gallery_full,
                    };
                }
                self.dirty_refresh = .quality_gc16;
            },
            .tap_focus => |pt| {
                if (self.screen == .viewfinder) {
                    _ = self.sensor_ctrl.triggerAutofocus(pt.x_pct, pt.y_pct);
                    self.dirty_refresh = .fast_du;
                }
            },
            .af_complete => |res| {
                self.sensor_ctrl.completeAutofocus(res.locked, res.score, res.dac_code);
                self.dirty_refresh = .fast_du;
            },
            .ev_up => {
                self.sensor_ctrl.adjustEvThirds(1);
                self.dirty_refresh = .fast_du;
            },
            .ev_down => {
                self.sensor_ctrl.adjustEvThirds(-1);
                self.dirty_refresh = .fast_du;
            },
            .cycle_flash_mode => {
                const candidate = self.sensor_ctrl.flash.mode.next();
                if (!self.sensor_ctrl.flash.setMode(candidate, self.sensor_ctrl.thermal)) {
                    self.notice = .flash_thermal_locked;
                } else {
                    self.notice = .none;
                }
                self.dirty_refresh = .fast_du;
            },
            .cycle_preview_mode => {
                self.sensor_ctrl.preview_mode = self.sensor_ctrl.preview_mode.next();
                self.dirty_refresh = .fast_du;
            },
            .set_mono_filter => |flt| {
                self.sensor_ctrl.mono_filter = flt;
                self.dirty_refresh = .fast_du;
            },
            .cycle_mono_filter => {
                self.sensor_ctrl.mono_filter = self.sensor_ctrl.mono_filter.next();
                self.dirty_refresh = .fast_du;
            },
            .set_resolution => |res| {
                self.sensor_ctrl.resolution = res;
                self.dirty_refresh = .fast_du;
            },
            .gallery_next => {
                if (self.screen == .gallery) {
                    self.gal.nextPhoto();
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_prev => {
                if (self.screen == .gallery) {
                    self.gal.prevPhoto();
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_request_delete => {
                if (self.screen == .gallery) {
                    _ = self.gal.requestDeleteSelected();
                    self.dirty_refresh = .fast_du;
                }
            },
            .gallery_confirm_delete => {
                if (self.screen == .gallery and self.gal.confirmDeleteSelected()) {
                    self.notice = .photo_deleted;
                    self.dirty_refresh = .quality_gc16;
                }
            },
            .gallery_cancel_delete => {
                self.gal.cancelDelete();
                self.dirty_refresh = .fast_du;
            },
            .update_thermal => |status| {
                self.sensor_ctrl.updateThermal(status);
                if (!status.allowsCamera()) {
                    self.notice = .camera_thermal_shutdown;
                } else if (!status.allowsFlash() and self.sensor_ctrl.flash.thermal_locked) {
                    self.notice = .flash_thermal_locked;
                }
                self.dirty_refresh = .fast_du;
            },
            .update_storage => |st| {
                self.gal.storage = st;
            },
            .exit_camera => {
                self.sensor_ctrl.safeShutdown();
                self.exit_requested = true;
                self.active = false;
                self.dirty_refresh = .quality_gc16;
            },
        }
    }

    pub fn tick(self: *CameraApp, dt_ms: u32) void {
        if (!self.active or self.screen != .viewfinder) return;
        if (self.sensor_ctrl.tick(dt_ms)) {
            self.dirty_refresh = switch (self.sensor_ctrl.preview_mode) {
                .a2_8hz_fast => .ultra_a2,
                .du_4hz_dither => .fast_du,
                .gc16_1hz_detail => .quality_gc16,
            };
        }
    }

    pub fn consumeRefreshHint(self: *CameraApp) RefreshHint {
        const hint = self.dirty_refresh;
        self.dirty_refresh = .none;
        return hint;
    }
};

test "camera end-to-end viewfinder, capture save, gallery browse/delete, and safe rail shutdown on exit" {
    var cam = CameraApp.init();
    cam.onEnter();
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());
    try std.testing.expectEqual(sensor.SensorState.previewing, cam.sensor_ctrl.state);

    cam.handleAction(.{ .tap_focus = .{ .x_pct = 50, .y_pct = 50 } });
    cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 900 } });
    cam.handleAction(.ev_up);
    cam.handleAction(.cycle_flash_mode); // auto
    cam.handleAction(.cycle_flash_mode); // on_strobe
    cam.handleAction(.{ .shutter_press = 1_700_000_000 });
    try std.testing.expectEqual(StatusNotice.saved_ok, cam.notice);
    try std.testing.expectEqual(@as(usize, 1), cam.gal.count);
    const saved_photo = cam.gal.current() orelse return error.TestUnexpectedResult;
    try std.testing.expect(saved_photo.flash_fired);

    // Opening gallery safely powers down sensor rails.
    cam.handleAction(.open_gallery);
    try std.testing.expectEqual(Screen.gallery, cam.screen);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());

    cam.handleAction(.gallery_request_delete);
    cam.handleAction(.gallery_confirm_delete);
    try std.testing.expectEqual(StatusNotice.photo_deleted, cam.notice);
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);

    // Return to viewfinder, then exit -- rails and torch must be cleanly off.
    cam.handleAction(.open_viewfinder);
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());
    cam.handleAction(.cycle_flash_mode); // torch
    try std.testing.expect(cam.sensor_ctrl.flash.torch_active);
    cam.handleAction(.exit_camera);
    try std.testing.expect(cam.exit_requested);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    try std.testing.expect(!cam.sensor_ctrl.flash.torch_active);
    try std.testing.expectEqual(sensor.SensorState.off, cam.sensor_ctrl.state);
}

test "camera handles thermal critical shutdown, sd errors, preview refresh hints, and suspend/resume rails" {
    var cam = CameraApp.init();
    cam.onEnter();
    cam.handleAction(.cycle_preview_mode); // a2_8hz_fast
    _ = cam.consumeRefreshHint();
    cam.tick(125);
    try std.testing.expectEqual(RefreshHint.ultra_a2, cam.consumeRefreshHint());

    // SD unmounted error surfaces cleanly and returns sensor to preview.
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = false, .free_kb = 0 } });
    cam.handleAction(.{ .shutter_press = 10 });
    try std.testing.expectEqual(StatusNotice.sd_not_mounted, cam.notice);
    try std.testing.expectEqual(sensor.SensorState.previewing, cam.sensor_ctrl.state);

    // Suspend powers down rails, resume powers back up cleanly.
    cam.onSuspend();
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    cam.onResume();
    try std.testing.expect(cam.sensor_ctrl.rails.isFullyActive());

    // Thermal critical immediately shuts down rails and blocks new powerUp.
    cam.handleAction(.{ .update_thermal = .critical });
    try std.testing.expectEqual(StatusNotice.camera_thermal_shutdown, cam.notice);
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
    cam.onResume();
    try std.testing.expect(!cam.sensor_ctrl.rails.isPowered());
}

test "camera preview_source switches cleanly between synthetic and live buffer frames and handles tiny tiles" {
    var cam = CameraApp.init();
    try std.testing.expectEqual(PreviewSource.buffer, cam.preview_source);
    cam.onEnter();
    try std.testing.expectEqual(PreviewSource.synthetic, cam.preview_source);
    try std.testing.expect(cam.has_preview);

    // Pushing a live sensor buffer switches cleanly back to `.buffer`.
    var live: [CameraApp.preview_w * CameraApp.preview_h]u8 = @splat(128);
    cam.setPreviewFrame(&live);
    try std.testing.expectEqual(PreviewSource.buffer, cam.preview_source);
    try std.testing.expect(cam.has_preview);

    // Re-synthesizing restores `.synthetic` and fills varied luma into `preview_luma`.
    cam.synthesizePreviewFrame();
    try std.testing.expectEqual(PreviewSource.synthetic, cam.preview_source);
    var min_v: u8 = 255;
    var max_v: u8 = 0;
    for (cam.preview_luma) |v| {
        if (v < min_v) min_v = v;
        if (v > max_v) max_v = v;
    }
    try std.testing.expect(max_v - min_v >= 180);

    // Tiny and non-multiple tile dimensions must render without panic or overflow.
    const sizes = [_]struct { w: u16, h: u16 }{
        .{ .w = 1, .h = 1 },
        .{ .w = 7, .h = 5 },
        .{ .w = 52, .h = 52 },
        .{ .w = 120, .h = 56 },
    };
    var strip = Scene.ColumnStrip{};
    var tile: [Scene.tile_w * Scene.tile_h]u8 = undefined;
    for (sizes) |s| {
        const params = Scene.FrameParams.init(s.w, s.h);
        const tw: u16 = @min(@as(u16, Scene.tile_w), s.w);
        const th: u16 = @min(@as(u16, Scene.tile_h), s.h);
        Scene.prepareStrip(&params, 0, tw, &strip);
        Scene.renderTile(&params, &strip, 0, 0, tw, th, null, &tile);
    }
}
