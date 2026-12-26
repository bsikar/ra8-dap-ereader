//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 4-bit grayscale Leica M11 Monochrom rangefinder renderer for the
//! first-party rear Camera app (RPi Cam 3 SC1223 / Sony IMX708 + DW9807 VCM AF
//! + TPS61052 flash). Draws full-bleed bilinear Bayer-dithered live preview,
//! rule-of-thirds + double-halo corner framing ticks, live 32-bin luminance
//! histogram, AA focus reticle + AF LOCK pill, compact EV scale, monochrome
//! filter pills, sculpted AA double-ring shutter trigger, and Gallery view.

const std = @import("std");
const canvas4 = @import("canvas4");
const cam_app = @import("app.zig");
const cam_sensor = @import("sensor.zig");

pub const RenderStats = struct {
    screen: cam_app.Screen,
    af_box_drawn: bool = false,
    histogram_drawn: bool = false,
    modal_drawn: bool = false,
};

const hist_bins: usize = 32;

const HistogramData = struct {
    bins: [hist_bins]u16 = @splat(0),
    max_bin: u16 = 1,
    mean_luma: u8 = 0,
    clip_low: bool = false,
    clip_high: bool = false,
};

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const cam_app.CameraApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            canvas.clear(canvas4.WHITE);

            return switch (app.screen) {
                .viewfinder => drawViewfinder(app, canvas, w, h),
                .gallery => drawGallery(app, canvas, w, h),
            };
        }

        fn drawViewfinder(app: *const cam_app.CameraApp, canvas: *Os.Canvas, w: u16, h: u16) RenderStats {
            var stats = RenderStats{ .screen = .viewfinder };

            // 1. Top Leica monochrome rangefinder exposure strip (y = 0..72)
            drawExposureHud(app, canvas, w, h);

            // 2. Full-bleed IMX708 Bayer-dithered viewfinder
            const has_filter_strip = h >= 340;
            const vf_x: u16 = 0;
            const vf_y: u16 = 72;
            const vf_w: u16 = w;
            const vf_h: u16 = if (has_filter_strip) (h -| 204) -| vf_y else h -| 208;

            if (vf_w >= 32 and vf_h >= 32) {
                if (app.has_preview) {
                    drawPreviewFrame(app, canvas, vf_x, vf_y, vf_w, vf_h);
                } else {
                    canvas4.fillRectDither(canvas, .{ .x = vf_x, .y = vf_y, .w = vf_w, .h = vf_h }, 216);
                }

                // Rule-of-thirds dashed grid + double-halo Leica corner framing ticks
                if (vf_w >= 96 and vf_h >= 96) {
                    const third_x = vf_w / 3;
                    const third_y = vf_h / 3;
                    drawDashedVLine(canvas, vf_x +| third_x, vf_y +| 24, vf_h -| 48);
                    drawDashedVLine(canvas, vf_x +| third_x * 2, vf_y +| 24, vf_h -| 48);
                    drawDashedHLine(canvas, vf_x +| 24, vf_y +| third_y, vf_w -| 48);
                    drawDashedHLine(canvas, vf_x +| 24, vf_y +| third_y * 2, vf_w -| 48);

                    const inset: u16 = 16;
                    if (vf_w > inset * 2 + 24 and vf_h > inset * 2 + 24) {
                        drawCornerTicks(canvas, vf_x +| inset, vf_y +| inset, vf_w -| inset * 2, vf_h -| inset * 2, 38, 4, canvas4.WHITE);
                        drawCornerTicks(canvas, vf_x +| inset +| 1, vf_y +| inset +| 1, vf_w -| (inset * 2 + 2), vf_h -| (inset * 2 + 2), 36, 2, canvas4.BLACK);
                    }
                }

                // Live 32-bin luminance histogram widget (top-right, clear of corner framing tick)
                if (vf_w >= 340 and vf_h >= 220) {
                    drawHistogramWidget(app, canvas, vf_x +| vf_w -| 262, vf_y +| 36, 224, 114);
                    stats.histogram_drawn = true;
                }

                // Precision AA focus reticle + AF LOCK pill
                drawFocusReticle(app, canvas, vf_x, vf_y, vf_w, vf_h);
                stats.af_box_drawn = true;

                // Compact Leica -2..0..+2 EV bias scale (bottom-left, clear of corner framing tick)
                if (vf_w >= 340 and vf_h >= 200) {
                    drawEvScale(app, canvas, vf_x +| 38, vf_y +| vf_h -| 78, 312, 44);
                }

                // Resolution & active monochrome filter micro-badge (bottom-right, clear of corner tick)
                if (vf_w >= 540 and vf_h >= 200) {
                    drawSpecBadge(app, canvas, vf_x +| vf_w -| 218, vf_y +| vf_h -| 74, 180, 36);
                }

                // Thermal or SD notice banner (top-left, avoiding corner ticks and histogram)
                if (app.notice != .none and vf_w >= 120) {
                    const banner_w: u16 = if (stats.histogram_drawn) vf_w -| 316 else vf_w -| 76;
                    if (banner_w >= 96) {
                        drawNoticeBanner(app.notice, canvas, vf_x +| 38, vf_y +| 36, banner_w, 48);
                    }
                }
            }

            // 3. Monochrome film filter pill strip (y = h - 204 .. h - 136)
            if (has_filter_strip and w >= 160) {
                drawFilterStrip(app, canvas, w, h -| 204);
            }

            // 4. Bottom Leica rangefinder shutter deck (exact interaction.zig hitbox: y >= h - 136)
            if (h >= 140) {
                drawShutterDeck(app, canvas, w, h -| 136);
            }

            return stats;
        }

        fn drawExposureHud(app: *const cam_app.CameraApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const hud_h: u16 = @min(h, 72);
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = hud_h }, canvas4.BLACK);
            if (h > 72) canvas.drawHLine(0, 71, w, canvas4.DARK_GRAY);
            if (h < 72) return;

            const style_mark = canvas4.FontStyle{ .scale = 2, .bold = true, .aa = true };
            const style_pill = canvas4.FontStyle{ .scale = 2, .bold = false, .aa = true };
            const style_pill_b = canvas4.FontStyle{ .scale = 2, .bold = true, .aa = true };

            if (w >= 140) {
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 24, .y = 0, .w = 108, .h = 72 },
                    "IMX708",
                    .left,
                    canvas4.WHITE,
                    canvas4.BLACK,
                    style_mark,
                );
            }
            if (w >= 390) {
                const pw: u16 = 216;
                canvas4.fillRoundedRect(canvas, 136, 16, pw, 40, 20, canvas4.BLACK);
                canvas4.strokeRoundedRect(canvas, 136, 16, pw, 40, 20, 2, canvas4.WHITE);
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 144, .y = 16, .w = pw -| 16, .h = 40 },
                    app.sensor_ctrl.preview_mode.label(),
                    .center,
                    canvas4.WHITE,
                    canvas4.BLACK,
                    style_pill,
                );
            }
            if (w > 660) {
                var exp_buf: [48]u8 = undefined;
                const exp_str = std.fmt.bufPrint(
                    &exp_buf,
                    "{s} \xC2\xB7 f/2.0 \xC2\xB7 ISO 400",
                    .{app.sensor_ctrl.shutterLabel()},
                ) catch "1/250s \xC2\xB7 f/2.0 \xC2\xB7 ISO 400";
                const mid_x: u16 = 364;
                const mid_w: u16 = (w -| 216) -| mid_x;
                if (mid_w >= 120) {
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = mid_x, .y = 0, .w = mid_w, .h = 72 },
                        exp_str,
                        .center,
                        canvas4.SILVER,
                        canvas4.BLACK,
                        style_pill,
                    );
                }
            }
            if (w > 220) {
                var ev_buf: [16]u8 = undefined;
                const ev_str = app.sensor_ctrl.formatEv(&ev_buf);
                canvas4.fillRoundedRect(canvas, w -| 204, 16, 180, 40, 20, canvas4.WHITE);
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = w -| 198, .y = 16, .w = 168, .h = 40 },
                    ev_str,
                    .center,
                    canvas4.BLACK,
                    canvas4.WHITE,
                    style_pill_b,
                );
            }
        }

        fn drawFocusReticle(app: *const cam_app.CameraApp, canvas: *Os.Canvas, vf_x: u16, vf_y: u16, vf_w: u16, vf_h: u16) void {
            const box_s: u16 = @min(@as(u16, 136), @min(vf_w, vf_h));
            const af_x_pct: u32 = @min(app.sensor_ctrl.af_roi.x_pct, 100);
            const af_y_pct: u32 = @min(app.sensor_ctrl.af_roi.y_pct, 100);
            const cx: u16 = vf_x +| @as(u16, @intCast((af_x_pct * vf_w) / 100));
            const cy: u16 = vf_y +| @as(u16, @intCast((af_y_pct * vf_h) / 100));
            const rx: u16 = std.math.clamp(cx -| (box_s / 2), vf_x, vf_x +| (vf_w -| box_s));
            const ry: u16 = std.math.clamp(cy -| (box_s / 2), vf_y, vf_y +| (vf_h -| box_s));
            const af_thick: u16 = switch (app.sensor_ctrl.af_state) {
                .locked => 4,
                .scanning => 3,
                else => 2,
            };

            drawCornerTicks(canvas, rx, ry, box_s, box_s, 28, af_thick + 2, canvas4.WHITE);
            drawCornerTicks(canvas, rx +| 1, ry +| 1, box_s -| 2, box_s -| 2, 26, af_thick, canvas4.BLACK);

            if (box_s >= 48) {
                const rcx: i32 = @intCast(rx +| box_s / 2);
                const rcy: i32 = @intCast(ry +| box_s / 2);
                canvas4.strokeCircleAA(canvas, rcx, rcy, 15, 3, canvas4.WHITE, canvas4.MID_GRAY);
                canvas4.strokeCircleAA(canvas, rcx, rcy, 14, 2, canvas4.BLACK, canvas4.WHITE);
                // Open-center rangefinder split crosshair arms with dark halo for bright scenes
                const cux: u16 = rx +| box_s / 2;
                const cuy: u16 = ry +| box_s / 2;
                canvas.fillRect(.{ .x = cux -| 28, .y = cuy -| 2, .w = 11, .h = 4 }, canvas4.BLACK);
                canvas.fillRect(.{ .x = cux +| 17, .y = cuy -| 2, .w = 11, .h = 4 }, canvas4.BLACK);
                canvas.fillRect(.{ .x = cux -| 2, .y = cuy -| 28, .w = 4, .h = 11 }, canvas4.BLACK);
                canvas.fillRect(.{ .x = cux -| 2, .y = cuy +| 17, .w = 4, .h = 11 }, canvas4.BLACK);
                canvas.fillRect(.{ .x = cux -| 27, .y = cuy -| 1, .w = 9, .h = 2 }, canvas4.WHITE);
                canvas.fillRect(.{ .x = cux +| 18, .y = cuy -| 1, .w = 9, .h = 2 }, canvas4.WHITE);
                canvas.fillRect(.{ .x = cux -| 1, .y = cuy -| 27, .w = 2, .h = 9 }, canvas4.WHITE);
                canvas.fillRect(.{ .x = cux -| 1, .y = cuy +| 18, .w = 2, .h = 9 }, canvas4.WHITE);
            }

            const af_lbl = switch (app.sensor_ctrl.af_state) {
                .idle => "AF READY",
                .scanning => "AF...",
                .locked => "AF LOCK",
                .failed => "AF FAIL",
            };
            const locked = app.sensor_ctrl.af_state == .locked;
            const pill_w: u16 = @min(@as(u16, 152), vf_w);
            const pill_h: u16 = 34;
            const pill_x: u16 = std.math.clamp(
                (rx +| box_s / 2) -| (pill_w / 2),
                vf_x +| 8,
                (vf_x +| vf_w) -| pill_w -| 8,
            );
            const can_below = ry +| box_s +| pill_h +| 18 <= vf_y +| vf_h;
            const can_above = ry >= vf_y +| pill_h +| 18;
            if ((can_below or can_above) and vf_w >= pill_w + 16) {
                const pill_y: u16 = if (can_below) ry +| box_s +| 14 else ry -| (pill_h +| 14);
                if (locked) {
                    canvas4.fillRoundedRect(canvas, pill_x, pill_y, pill_w, pill_h, pill_h / 2, canvas4.BLACK);
                    canvas4.strokeRoundedRect(canvas, pill_x, pill_y, pill_w, pill_h, pill_h / 2, 2, canvas4.WHITE);
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = pill_x +| 8, .y = pill_y, .w = pill_w -| 16, .h = pill_h },
                        af_lbl,
                        .center,
                        canvas4.WHITE,
                        canvas4.BLACK,
                        .{ .scale = 2, .bold = true, .aa = true },
                    );
                } else {
                    canvas4.fillRoundedRect(canvas, pill_x, pill_y, pill_w, pill_h, pill_h / 2, canvas4.WHITE);
                    canvas4.strokeRoundedRect(canvas, pill_x, pill_y, pill_w, pill_h, pill_h / 2, 2, canvas4.BLACK);
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = pill_x +| 8, .y = pill_y, .w = pill_w -| 16, .h = pill_h },
                        af_lbl,
                        .center,
                        canvas4.BLACK,
                        canvas4.WHITE,
                        .{ .scale = 2, .bold = false, .aa = true },
                    );
                }
            }
        }

        fn computeHistogram(app: *const cam_app.CameraApp) HistogramData {
            var hist = HistogramData{};
            if (!app.has_preview) return hist;
            const pw: usize = cam_app.CameraApp.preview_w;
            const ph: usize = cam_app.CameraApp.preview_h;
            const flt = app.sensor_ctrl.mono_filter;
            const ev = app.sensor_ctrl.ev_thirds;

            var sum: u64 = 0;
            var count: u64 = 0;
            var y: usize = 0;
            while (y < ph) : (y += 2) {
                const is_sky = y < 60;
                const row_off = y * pw;
                var x: usize = 0;
                while (x < pw) : (x += 2) {
                    const mapped = flt.mapLuma(app.preview_luma[row_off + x], ev, is_sky);
                    const bin: usize = mapped >> 3;
                    hist.bins[bin] +|= 1;
                    sum += mapped;
                    count += 1;
                }
            }
            var max_b: u16 = 1;
            for (hist.bins) |b| {
                if (b > max_b) max_b = b;
            }
            hist.max_bin = max_b;
            hist.mean_luma = if (count > 0) @intCast(sum / count) else 0;
            hist.clip_low = hist.bins[0] > @max(count / 20, 8);
            hist.clip_high = hist.bins[hist_bins - 1] > @max(count / 20, 8);
            return hist;
        }

        fn drawHistogramWidget(app: *const cam_app.CameraApp, canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16) void {
            if (w < 120 or h < 72) return;
            canvas4.drawCardElevated(canvas, x, y, w, h, 10, canvas4.WHITE, canvas4.BLACK, 1);

            const hist = computeHistogram(app);
            canvas4.drawTextAligned(
                canvas,
                .{ .x = x +| 12, .y = y +| 6, .w = 88, .h = 20 },
                "HISTOGRAM",
                .left,
                canvas4.DARK_GRAY,
                canvas4.WHITE,
                .{ .scale = 1, .bold = true, .aa = false },
            );
            var mbuf: [16]u8 = undefined;
            const mstr = std.fmt.bufPrint(&mbuf, "AVG {d}", .{hist.mean_luma}) catch "AVG 0";
            canvas4.drawTextAligned(
                canvas,
                .{ .x = x +| w -| 84, .y = y +| 6, .w = 72, .h = 20 },
                mstr,
                .right,
                canvas4.BLACK,
                canvas4.WHITE,
                .{ .scale = 1, .bold = true, .aa = false },
            );

            const plot_x: u16 = x +| 16;
            const plot_y: u16 = y +| 28;
            const plot_w: u16 = w -| 32;
            const plot_h: u16 = h -| 44;
            if (plot_w < 32 or plot_h < 16) return;

            canvas.fillRect(.{ .x = plot_x, .y = plot_y, .w = plot_w, .h = plot_h }, canvas4.PAPER_WARM);
            // Quarter-zone vertical reference hairlines (25%, 50%, 75%)
            for ([_]u16{ 1, 2, 3 }) |q| {
                canvas.drawVLine(plot_x +| (plot_w * q) / 4, plot_y, plot_h, canvas4.LIGHT_GRAY);
            }

            const bar_w: u16 = @max(plot_w / @as(u16, hist_bins), 2);
            for (hist.bins, 0..) |cnt, idx| {
                const bx: u16 = plot_x +| @as(u16, @intCast(idx)) *| bar_w;
                if (bx >= plot_x +| plot_w) break;
                const bh: u16 = @intCast((@as(u32, cnt) * plot_h) / hist.max_bin);
                if (bh > 0) {
                    const shade: u4 = if (idx < 5) canvas4.BLACK else if (idx > 26) canvas4.SLATE else canvas4.INK_SOFT;
                    canvas.fillRect(.{
                        .x = bx,
                        .y = (plot_y +| plot_h) -| bh,
                        .w = @min(bar_w -| 1, (plot_x +| plot_w) -| bx),
                        .h = bh,
                    }, shade);
                }
            }
            canvas.drawHLine(plot_x, plot_y +| plot_h, plot_w, canvas4.BLACK);

            // Shadow / highlight clipping indicator dots on baseline corners
            if (hist.clip_low) {
                canvas.fillRect(.{ .x = plot_x, .y = plot_y +| plot_h +| 4, .w = 6, .h = 6 }, canvas4.BLACK);
            }
            if (hist.clip_high) {
                canvas.fillRect(.{ .x = (plot_x +| plot_w) -| 6, .y = plot_y +| plot_h +| 4, .w = 6, .h = 6 }, canvas4.BLACK);
            }
        }

        fn drawEvScale(app: *const cam_app.CameraApp, canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16) void {
            if (w < 160 or h < 32) return;
            canvas4.fillRoundedRect(canvas, x, y, w, h, 12, canvas4.WHITE);
            canvas4.strokeRoundedRect(canvas, x, y, w, h, 12, 2, canvas4.BLACK);

            const st = canvas4.FontStyle{ .scale = 1, .bold = true, .aa = false };
            canvas4.drawTextAligned(canvas, .{ .x = x +| 10, .y = y, .w = 28, .h = h }, "-2", .left, canvas4.BLACK, canvas4.WHITE, st);
            canvas4.drawTextAligned(canvas, .{ .x = x +| w -| 38, .y = y, .w = 28, .h = h }, "+2", .right, canvas4.BLACK, canvas4.WHITE, st);

            const rail_x: u16 = x +| 46;
            const rail_w: u16 = w -| 92;
            const rail_y: u16 = y +| h / 2;
            canvas.drawHLine(rail_x, rail_y, rail_w, canvas4.MID_GRAY);

            // 13 third-stop precision ticks from -2.0 EV to +2.0 EV
            var step: u16 = 0;
            while (step <= 12) : (step += 1) {
                const tx: u16 = rail_x +| @as(u16, @intCast((@as(u32, step) * rail_w) / 12));
                const major = (step % 3) == 0;
                const half_h: u16 = if (major) 7 else 3;
                canvas.fillRect(.{ .x = tx, .y = rail_y -| half_h, .w = if (major) 2 else 1, .h = half_h * 2 + 1 }, if (major) canvas4.BLACK else canvas4.SLATE);
            }

            const clamped_ev: i32 = std.math.clamp(
                @as(i32, app.sensor_ctrl.ev_thirds),
                cam_sensor.ev_min_thirds,
                cam_sensor.ev_max_thirds,
            );
            const ev_norm: u32 = @intCast(clamped_ev - cam_sensor.ev_min_thirds);
            const ev_span: u32 = @intCast(@as(i32, cam_sensor.ev_max_thirds) - cam_sensor.ev_min_thirds);
            const ev_px: i32 = @intCast(rail_x +| @as(u16, @intCast((ev_norm * rail_w) / ev_span)));
            canvas4.fillCircleAA(canvas, ev_px, @intCast(rail_y), 8, canvas4.BLACK, canvas4.WHITE);
            canvas4.fillCircleAA(canvas, ev_px, @intCast(rail_y), 3, canvas4.WHITE, canvas4.BLACK);
        }

        fn drawSpecBadge(app: *const cam_app.CameraApp, canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16) void {
            const mp_lbl = switch (app.sensor_ctrl.resolution) {
                .binned_1536x864 => "1.3MP",
                .hd_2304x1296 => "3MP",
                .full_4608x2592 => "12MP",
            };
            var buf: [32]u8 = undefined;
            const txt = std.fmt.bufPrint(&buf, "{s} \xC2\xB7 {s}", .{
                mp_lbl,
                app.sensor_ctrl.mono_filter.label(),
            }) catch "3MP \xC2\xB7 STD";
            canvas4.fillRoundedRect(canvas, x, y, w, h, h / 2, canvas4.WHITE);
            canvas4.strokeRoundedRect(canvas, x, y, w, h, h / 2, 2, canvas4.BLACK);
            canvas4.drawTextAligned(
                canvas,
                .{ .x = x +| 8, .y = y, .w = w -| 16, .h = h },
                txt,
                .center,
                canvas4.BLACK,
                canvas4.WHITE,
                .{ .scale = 1, .bold = true, .aa = false },
            );
        }

        fn drawNoticeBanner(notice: cam_app.StatusNotice, canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16) void {
            const msg = switch (notice) {
                .none => return,
                .saved_ok => "PHOTO SAVED TO SD",
                .sd_not_mounted => "SD CARD NOT MOUNTED",
                .storage_full => "SD STORAGE FULL",
                .gallery_full => "GALLERY INDEX FULL",
                .flash_thermal_locked => "FLASH THERMAL LOCKOUT",
                .camera_thermal_shutdown => "CAMERA THERMAL SHUTDOWN",
                .photo_deleted => "PHOTO DELETED",
            };
            canvas4.drawCard(canvas, x, y, w, h, 12, canvas4.BLACK, canvas4.WHITE, 2, false);
            canvas4.drawTextAligned(
                canvas,
                .{ .x = x +| 12, .y = y, .w = w -| 24, .h = h },
                msg,
                .center,
                canvas4.WHITE,
                canvas4.BLACK,
                .{ .scale = 2, .bold = true, .aa = true },
            );
        }

        fn drawFilterStrip(app: *const cam_app.CameraApp, canvas: *Os.Canvas, w: u16, strip_y: u16) void {
            canvas.fillRect(.{ .x = 0, .y = strip_y, .w = w, .h = 68 }, canvas4.PAPER_WARM);
            canvas.fillRect(.{ .x = 0, .y = strip_y, .w = w, .h = 2 }, canvas4.BLACK);

            const gap: u16 = 16;
            const pill_w: u16 = @min(@as(u16, 180), (w -| 72) / 4);
            if (pill_w < 24) return;
            const total_w: u16 = pill_w * 4 + gap * 3;
            const start_x: u16 = (w -| total_w) / 2;
            const pill_y: u16 = strip_y +| 13;
            const pill_h: u16 = 42;

            const filters = [_]cam_sensor.MonoFilter{ .standard, .high_contrast, .yellow, .red };
            for (filters, 0..) |flt, idx| {
                const px: u16 = start_x +| @as(u16, @intCast(idx)) *| (pill_w +| gap);
                const active = app.sensor_ctrl.mono_filter == flt;
                if (active) {
                    canvas4.fillRoundedRect(canvas, px, pill_y, pill_w, pill_h, pill_h / 2, canvas4.BLACK);
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = px +| 6, .y = pill_y, .w = pill_w -| 12, .h = pill_h },
                        flt.label(),
                        .center,
                        canvas4.WHITE,
                        canvas4.BLACK,
                        .{ .scale = 2, .bold = true, .aa = true },
                    );
                } else {
                    canvas4.fillRoundedRect(canvas, px, pill_y, pill_w, pill_h, pill_h / 2, canvas4.WHITE);
                    canvas4.strokeRoundedRect(canvas, px, pill_y, pill_w, pill_h, pill_h / 2, 2, canvas4.DARK_GRAY);
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = px +| 6, .y = pill_y, .w = pill_w -| 12, .h = pill_h },
                        flt.label(),
                        .center,
                        canvas4.INK_SOFT,
                        canvas4.WHITE,
                        .{ .scale = 2, .bold = false, .aa = true },
                    );
                }
            }
        }

        fn drawShutterDeck(app: *const cam_app.CameraApp, canvas: *Os.Canvas, w: u16, bar_y: u16) void {
            canvas.fillRect(.{ .x = 0, .y = bar_y, .w = w, .h = 136 }, canvas4.PAPER_WARM);
            canvas4.drawRule(canvas, 0, bar_y, w, canvas4.SILVER, false);

            // Left: Gallery card with live miniature preview frame + photo count
            if (w >= 260) {
                const gx: u16 = 24;
                const gy: u16 = bar_y +| 26;
                const gw: u16 = 192;
                const gh: u16 = 84;
                canvas4.drawCardElevated(canvas, gx, gy, gw, gh, 14, canvas4.WHITE, canvas4.BLACK, 1);

                // Miniature framed preview swatch on left side of Gallery card
                const tx: u16 = gx +| 14;
                const ty: u16 = gy +| 16;
                if (app.has_preview) {
                    drawMiniThumb(app, canvas, tx, ty, 52, 52);
                } else {
                    canvas4.fillRoundedRectDither(canvas, tx, ty, 52, 52, 6, 200);
                }
                canvas.strokeRect(.{ .x = tx, .y = ty, .w = 52, .h = 52 }, 2, canvas4.BLACK);

                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = gx +| 76, .y = gy +| 16, .w = gw -| 86, .h = 26 },
                    "GALLERY",
                    .left,
                    canvas4.BLACK,
                    canvas4.WHITE,
                    .{ .scale = 1, .bold = true, .aa = false },
                );
                var cbuf: [20]u8 = undefined;
                const cstr = std.fmt.bufPrint(&cbuf, "{d} PHOTOS", .{app.gal.count}) catch "0";
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = gx +| 76, .y = gy +| 44, .w = gw -| 86, .h = 24 },
                    cstr,
                    .left,
                    canvas4.SLATE,
                    canvas4.WHITE,
                    .{ .scale = 1, .bold = false, .aa = false },
                );
            }

            // Center: Sculpted Leica M11 Monochrom AA double-ring circular shutter trigger
            if (w >= 116) {
                const sh_cx: i32 = @intCast(w / 2);
                const sh_cy: i32 = @as(i32, @intCast(bar_y)) + 68;
                canvas4.fillCircleAA(canvas, sh_cx + 2, sh_cy + 3, 52, canvas4.SILVER, canvas4.PAPER_WARM);
                canvas4.fillCircleAA(canvas, sh_cx, sh_cy, 50, canvas4.WHITE, canvas4.PAPER_WARM);
                canvas4.strokeCircleAA(canvas, sh_cx, sh_cy, 50, 4, canvas4.BLACK, canvas4.PAPER_WARM);
                canvas4.fillCircleAA(canvas, sh_cx, sh_cy, 38, canvas4.BLACK, canvas4.WHITE);
                canvas4.strokeCircleAA(canvas, sh_cx, sh_cy, 25, 2, canvas4.SILVER, canvas4.BLACK);
                canvas4.fillCircleAA(canvas, sh_cx, sh_cy, 6, canvas4.DARK_GRAY, canvas4.BLACK);
            }

            // Right: Flash / Torch mode card with active state inversion
            if (w > 460) {
                const fx: u16 = w -| 216;
                const fy: u16 = bar_y +| 26;
                const fw: u16 = 192;
                const fh: u16 = 84;
                const lit = app.sensor_ctrl.flash.mode == .on_strobe or app.sensor_ctrl.flash.mode == .torch;
                const bg = if (lit) canvas4.BLACK else canvas4.WHITE;
                const fg = if (lit) canvas4.WHITE else canvas4.BLACK;
                const sub_fg = if (lit) canvas4.SILVER else canvas4.SLATE;
                canvas4.drawCardElevated(canvas, fx, fy, fw, fh, 14, bg, canvas4.BLACK, 1);
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = fx +| 12, .y = fy +| 14, .w = fw -| 24, .h = 30 },
                    app.sensor_ctrl.flash.mode.label(),
                    .center,
                    fg,
                    bg,
                    .{ .scale = 2, .bold = true, .aa = true },
                );
                const sub = if (app.sensor_ctrl.flash.thermal_locked) "THERMAL LOCK" else "TPS61052";
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = fx +| 12, .y = fy +| 48, .w = fw -| 24, .h = 22 },
                    sub,
                    .center,
                    sub_fg,
                    bg,
                    .{ .scale = 1, .bold = false, .aa = false },
                );
            }
        }

        fn drawDashedVLine(canvas: *Os.Canvas, x: u16, y: u16, len: u16) void {
            var dy: u16 = 0;
            while (dy < len) : (dy += 14) {
                const seg: u16 = @min(@as(u16, 6), len -| dy);
                canvas.drawVLine(x, y +| dy, seg, canvas4.WHITE);
                if (dy + 6 < len) {
                    canvas.drawVLine(x, y +| dy +| 6, @min(@as(u16, 2), len -| (dy +| 6)), canvas4.DARK_GRAY);
                }
            }
        }

        fn drawDashedHLine(canvas: *Os.Canvas, x: u16, y: u16, len: u16) void {
            var dx: u16 = 0;
            while (dx < len) : (dx += 14) {
                const seg: u16 = @min(@as(u16, 6), len -| dx);
                canvas.drawHLine(x +| dx, y, seg, canvas4.WHITE);
                if (dx + 6 < len) {
                    canvas.drawHLine(x +| dx +| 6, y, @min(@as(u16, 2), len -| (dx +| 6)), canvas4.DARK_GRAY);
                }
            }
        }

        fn drawCornerTicks(canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16, len: u16, thick: u16, color: u4) void {
            if (w < 6 or h < 6) return;
            const l = @min(len, @min(w / 3, h / 3));
            const t = @max(@min(thick, l), 1);
            canvas.fillRect(.{ .x = x, .y = y, .w = l, .h = t }, color);
            canvas.fillRect(.{ .x = x, .y = y, .w = t, .h = l }, color);
            canvas.fillRect(.{ .x = (x +| w) -| l, .y = y, .w = l, .h = t }, color);
            canvas.fillRect(.{ .x = (x +| w) -| t, .y = y, .w = t, .h = l }, color);
            canvas.fillRect(.{ .x = x, .y = (y +| h) -| t, .w = l, .h = t }, color);
            canvas.fillRect(.{ .x = x, .y = (y +| h) -| l, .w = t, .h = l }, color);
            canvas.fillRect(.{ .x = (x +| w) -| l, .y = (y +| h) -| t, .w = l, .h = t }, color);
            canvas.fillRect(.{ .x = (x +| w) -| t, .y = (y +| h) -| l, .w = t, .h = l }, color);
        }

        fn sampleBilinearFiltered(app: *const cam_app.CameraApp, sx_fp: u32, sy_fp: u32) u8 {
            const pw: usize = cam_app.CameraApp.preview_w;
            const ph: usize = cam_app.CameraApp.preview_h;
            const x0: usize = @min(sx_fp >> 8, pw - 1);
            const y0: usize = @min(sy_fp >> 8, ph - 1);
            const x1: usize = @min(x0 + 1, pw - 1);
            const y1: usize = @min(y0 + 1, ph - 1);
            const fx: u32 = sx_fp & 0xFF;
            const fy: u32 = sy_fp & 0xFF;
            const ix: u32 = 256 - fx;
            const iy: u32 = 256 - fy;

            const p00: u32 = app.preview_luma[y0 * pw + x0];
            const p10: u32 = app.preview_luma[y0 * pw + x1];
            const p01: u32 = app.preview_luma[y1 * pw + x0];
            const p11: u32 = app.preview_luma[y1 * pw + x1];

            const top: u32 = (p00 * ix + p10 * fx) >> 8;
            const bot: u32 = (p01 * ix + p11 * fx) >> 8;
            const interp: u8 = @intCast((top * iy + bot * fy) >> 8);
            return app.sensor_ctrl.mono_filter.mapLuma(interp, app.sensor_ctrl.ev_thirds, y0 < 60);
        }

        fn drawPreviewFrame(app: *const cam_app.CameraApp, canvas: *Os.Canvas, vf_x: u16, vf_y: u16, vf_w: u16, vf_h: u16) void {
            const pw: u32 = cam_app.CameraApp.preview_w;
            const ph: u32 = cam_app.CameraApp.preview_h;
            if (vf_w == 0 or vf_h == 0) return;

            if (@hasDecl(Os.Canvas, "setPixel") or @hasDecl(Os.Canvas, "blitGray8")) {
                var row_buf: [1088]u8 = undefined;
                const draw_w: u16 = @min(vf_w, @as(u16, @intCast(row_buf.len)));
                const x_denom: u32 = @max(@as(u32, draw_w) -| 1, 1);
                const y_denom: u32 = @max(@as(u32, vf_h) -| 1, 1);
                var dy: u16 = 0;
                while (dy < vf_h) : (dy += 1) {
                    const sy_fp: u32 = (@as(u32, dy) * ((ph - 1) << 8)) / y_denom;
                    var dx: u16 = 0;
                    while (dx < draw_w) : (dx += 1) {
                        const sx_fp: u32 = (@as(u32, dx) * ((pw - 1) << 8)) / x_denom;
                        const g8 = sampleBilinearFiltered(app, sx_fp, sy_fp);
                        if (@hasDecl(Os.Canvas, "setPixel")) {
                            row_buf[dx] = g8;
                        } else {
                            row_buf[dx] = @as(u8, canvas4.bayerGray4(vf_x +| dx, vf_y +| dy, g8)) * 17;
                        }
                    }
                    if (@hasDecl(Os.Canvas, "setPixel")) {
                        canvas4.blitGray8Dither(canvas, .{ .x = vf_x, .y = vf_y +| dy, .w = draw_w, .h = 1 }, row_buf[0..draw_w], draw_w);
                    } else {
                        canvas.blitGray8(.{ .x = vf_x, .y = vf_y +| dy, .w = draw_w, .h = 1 }, row_buf[0..draw_w], draw_w);
                    }
                }
            } else {
                const tile: u16 = 16;
                var dy: u16 = 0;
                while (dy < vf_h) : (dy += tile) {
                    const sy: usize = (@as(u32, dy) * ph) / vf_h;
                    const row_off = sy * pw;
                    var dx: u16 = 0;
                    while (dx < vf_w) : (dx += tile) {
                        const sx: usize = (@as(u32, dx) * pw) / vf_w;
                        const g8 = app.sensor_ctrl.mono_filter.mapLuma(app.preview_luma[row_off + sx], app.sensor_ctrl.ev_thirds, sy < 60);
                        canvas.fillRect(
                            .{ .x = vf_x +| dx, .y = vf_y +| dy, .w = @min(tile, vf_w -| dx), .h = @min(tile, vf_h -| dy) },
                            canvas4.bayerGray4(vf_x +| dx, vf_y +| dy, g8),
                        );
                    }
                }
            }
        }

        fn drawMiniThumb(app: *const cam_app.CameraApp, canvas: *Os.Canvas, x: u16, y: u16, tw: u16, th: u16) void {
            if (@hasDecl(Os.Canvas, "setPixel")) {
                drawPreviewFrame(app, canvas, x, y, tw, th);
            } else {
                const cell: u16 = 8;
                const pw: u32 = cam_app.CameraApp.preview_w;
                const ph: u32 = cam_app.CameraApp.preview_h;
                var dy: u16 = 0;
                while (dy < th) : (dy += cell) {
                    const sy: usize = (@as(u32, dy) * ph) / th;
                    var dx: u16 = 0;
                    while (dx < tw) : (dx += cell) {
                        const sx: usize = (@as(u32, dx) * pw) / tw;
                        const g8 = app.sensor_ctrl.mono_filter.mapLuma(app.preview_luma[sy * pw + sx], app.sensor_ctrl.ev_thirds, sy < 60);
                        canvas.fillRect(.{ .x = x +| dx, .y = y +| dy, .w = @min(cell, tw -| dx), .h = @min(cell, th -| dy) }, @truncate(g8 >> 4));
                    }
                }
            }
        }

        fn drawGallery(app: *const cam_app.CameraApp, canvas: *Os.Canvas, w: u16, h: u16) RenderStats {
            // Top editorial header (y = 0..68)
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = @min(h, 68) }, canvas4.PAPER_WARM);
            if (h > 68) canvas4.drawRule(canvas, 0, 68, w, canvas4.BLACK, false);

            if (w >= 460 and h >= 68) {
                canvas4.fillRoundedRect(canvas, 16, 14, 164, 40, 20, canvas4.WHITE);
                canvas4.strokeRoundedRect(canvas, 16, 14, 164, 40, 20, 2, canvas4.BLACK);
                canvas4.drawIcon(canvas, .back, 32, 23, 20, canvas4.BLACK, canvas4.WHITE);
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 58, .y = 14, .w = 110, .h = 40 },
                    "CAMERA",
                    .left,
                    canvas4.BLACK,
                    canvas4.WHITE,
                    .{ .scale = 2, .bold = true, .aa = true },
                );
            }
            if (w >= 260 and h >= 68) {
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 180, .y = 0, .w = w -| 360, .h = 68 },
                    "PHOTO GALLERY",
                    .center,
                    canvas4.BLACK,
                    canvas4.PAPER_WARM,
                    .{ .scale = 2, .bold = true, .aa = true },
                );
            }
            if (w > 220 and h >= 68) {
                var cbuf: [24]u8 = undefined;
                const cnt = if (app.gal.count > 0) "DELETE" else std.fmt.bufPrint(&cbuf, "{d} PHOTOS", .{app.gal.count}) catch "0";
                canvas4.fillRoundedRect(canvas, w -| 184, 14, 168, 40, 20, canvas4.WHITE);
                canvas4.strokeRoundedRect(canvas, w -| 184, 14, 168, 40, 20, 2, canvas4.BLACK);
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = w -| 176, .y = 14, .w = 152, .h = 40 },
                    cnt,
                    .center,
                    canvas4.BLACK,
                    canvas4.WHITE,
                    .{ .scale = 2, .bold = true, .aa = true },
                );
            }

            // Main photo frame + Leica EXIF plate
            if (app.gal.current()) |p| {
                const frame_w: u16 = w -| 64;
                const frame_h: u16 = @min(@as(u16, 980), h -| 316);
                if (frame_w >= 80 and frame_h >= 120) {
                    canvas4.drawCardElevated(canvas, 32, 88, frame_w, frame_h, 16, canvas4.WHITE, canvas4.BLACK, 2);
                    const img_h: u16 = frame_h -| 116;
                    if (app.has_preview and frame_w >= 96 and img_h >= 64) {
                        drawPreviewFrame(app, canvas, 52, 108, frame_w -| 40, img_h);
                        canvas.strokeRect(.{ .x = 52, .y = 108, .w = frame_w -| 40, .h = img_h }, 2, canvas4.BLACK);
                    }
                    const meta_y: u16 = 88 +| frame_h -| 96;
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = 52, .y = meta_y +| 8, .w = frame_w -| 40, .h = 36 },
                        p.path(),
                        .center,
                        canvas4.BLACK,
                        canvas4.WHITE,
                        .{ .scale = 2, .bold = true, .aa = true },
                    );
                    var mbuf: [72]u8 = undefined;
                    const flash_tag = if (p.flash_fired) "FLASH" else "NO FLASH";
                    const meta = std.fmt.bufPrint(&mbuf, "{d}x{d} \xC2\xB7 {d} KB \xC2\xB7 {s}", .{
                        p.width,
                        p.height,
                        p.size_kb,
                        flash_tag,
                    }) catch "";
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = 52, .y = meta_y +| 48, .w = frame_w -| 40, .h = 30 },
                        meta,
                        .center,
                        canvas4.SLATE,
                        canvas4.WHITE,
                        .{ .scale = 2, .bold = false, .aa = true },
                    );
                }
            } else if (w >= 120 and h >= 200) {
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 32, .y = 220, .w = w -| 64, .h = 44 },
                    "No captures stored on microSD",
                    .center,
                    canvas4.MID_GRAY,
                    canvas4.WHITE,
                    .{ .scale = 2, .bold = false, .aa = true },
                );
            }

            // Bottom filmstrip matching exact interaction.zig hitbox (strip_y = 92 + (h - 380) + 68)
            if (h >= 380 and w >= 200 and app.gal.count > 0) {
                const ph: u16 = h -| 380;
                const strip_y: u16 = 92 +| ph +| 68;
                if (strip_y +| 96 <= h) {
                    const max_vis: usize = @min(app.gal.count, @as(usize, (w -| 48) / 156));
                    for (0..max_vis) |idx| {
                        const tx: u16 = 32 +| @as(u16, @intCast(idx)) *| 156;
                        const selected = idx == app.gal.selected_index;
                        canvas4.drawCardElevated(
                            canvas,
                            tx,
                            strip_y,
                            140,
                            96,
                            10,
                            if (selected) canvas4.BLACK else canvas4.WHITE,
                            canvas4.BLACK,
                            if (selected) 2 else 1,
                        );
                        if (app.has_preview) {
                            drawMiniThumb(app, canvas, tx +| 10, strip_y +| 10, 120, 56);
                            canvas.strokeRect(.{ .x = tx +| 10, .y = strip_y +| 10, .w = 120, .h = 56 }, 1, if (selected) canvas4.WHITE else canvas4.BLACK);
                        }
                        var idbuf: [16]u8 = undefined;
                        const idlbl = std.fmt.bufPrint(&idbuf, "#{d:0>3}", .{app.gal.entries[idx].id}) catch "#001";
                        canvas4.drawTextAligned(
                            canvas,
                            .{ .x = tx +| 8, .y = strip_y +| 70, .w = 124, .h = 22 },
                            idlbl,
                            .center,
                            if (selected) canvas4.WHITE else canvas4.BLACK,
                            if (selected) canvas4.BLACK else canvas4.WHITE,
                            .{ .scale = 1, .bold = true, .aa = false },
                        );
                    }
                }
            }

            // Two-step delete confirmation modal (exact interaction.zig hitbox)
            if (app.gal.delete_confirm_pending) {
                if (w >= 160 and h >= 160) {
                    const mw: u16 = @min(@as(u16, 620), w -| 80);
                    const mh: u16 = @min(@as(u16, 220), h -| 40);
                    const mx: u16 = (w -| mw) / 2;
                    const my: u16 = (h -| mh) / 2;
                    canvas4.drawCardElevated(canvas, mx, my, mw, mh, 18, canvas4.WHITE, canvas4.BLACK, 3);
                    canvas4.strokeRoundedRect(canvas, mx, my, mw, mh, 18, 3, canvas4.BLACK);
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = mx +| 24, .y = my +| 36, .w = mw -| 48, .h = 40 },
                        "DELETE THIS PHOTO?",
                        .center,
                        canvas4.BLACK,
                        canvas4.WHITE,
                        .{ .scale = 2, .bold = true, .aa = true },
                    );
                    if (mw >= 480 and mh >= 190) {
                        canvas4.fillRoundedRect(canvas, mx +| 40, my +| 128, 200, 56, 28, canvas4.WHITE);
                        canvas4.strokeRoundedRect(canvas, mx +| 40, my +| 128, 200, 56, 28, 2, canvas4.BLACK);
                        canvas4.drawTextAligned(
                            canvas,
                            .{ .x = mx +| 48, .y = my +| 128, .w = 184, .h = 56 },
                            "CANCEL",
                            .center,
                            canvas4.BLACK,
                            canvas4.WHITE,
                            .{ .scale = 2, .bold = false, .aa = true },
                        );
                        canvas4.fillRoundedRect(canvas, mx +| mw -| 240, my +| 128, 200, 56, 28, canvas4.BLACK);
                        canvas4.drawTextAligned(
                            canvas,
                            .{ .x = mx +| mw -| 232, .y = my +| 128, .w = 184, .h = 56 },
                            "DELETE",
                            .center,
                            canvas4.WHITE,
                            canvas4.BLACK,
                            .{ .scale = 2, .bold = true, .aa = true },
                        );
                    }
                }
                return .{ .screen = .gallery, .modal_drawn = true };
            }

            return .{ .screen = .gallery };
        }
    };
}

test "camera renderer produces distinct framebuffers for viewfinder, af-lock, filters, gallery, and delete modal" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = canvas4.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(canvas4);

    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    const s1 = R.draw(&cam, &canvas);
    try std.testing.expect(s1.af_box_drawn);
    try std.testing.expect(s1.histogram_drawn);
    const crc_vf = canvas.crc32();

    cam.handleAction(.{ .set_mono_filter = .red });
    _ = R.draw(&cam, &canvas);
    const crc_red = canvas.crc32();

    cam.handleAction(.{ .tap_focus = .{ .x_pct = 30, .y_pct = 40 } });
    cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 880, .dac_code = 610 } });
    _ = R.draw(&cam, &canvas);
    const crc_af = canvas.crc32();

    cam.handleAction(.{ .shutter_press = 100 });
    cam.handleAction(.open_gallery);
    const s3 = R.draw(&cam, &canvas);
    try std.testing.expect(!s3.modal_drawn);
    const crc_gal = canvas.crc32();

    cam.handleAction(.gallery_request_delete);
    const s4 = R.draw(&cam, &canvas);
    try std.testing.expect(s4.modal_drawn);
    const crc_del = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_vf != crc_red);
    try std.testing.expect(crc_red != crc_af);
    try std.testing.expect(crc_af != crc_gal);
    try std.testing.expect(crc_gal != crc_del);
}

test "camera renderer handles narrow canvases and out-of-range EV/AF ROI without panicking" {
    const R = Renderer(canvas4);
    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    cam.notice = .flash_thermal_locked;

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
    };

    for (dims) |d| {
        const buf_len = (@as(usize, d.w) * d.h + 1) / 2;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var canvas = canvas4.Canvas{ .w = d.w, .h = d.h, .pixels = buf };

        cam.screen = .viewfinder;
        cam.sensor_ctrl.ev_thirds = std.math.minInt(i8);
        cam.sensor_ctrl.af_roi = .{ .x_pct = 255, .y_pct = 255 };
        _ = R.draw(&cam, &canvas);

        cam.sensor_ctrl.ev_thirds = std.math.maxInt(i8);
        _ = R.draw(&cam, &canvas);

        cam.sensor_ctrl.ev_thirds = 0;
        cam.handleAction(.{ .shutter_press = 100 });
        cam.handleAction(.open_gallery);
        _ = R.draw(&cam, &canvas);
        cam.handleAction(.gallery_request_delete);
        _ = R.draw(&cam, &canvas);
        cam.handleAction(.gallery_cancel_delete);
        cam.handleAction(.open_viewfinder);
        try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    }
}

test "camera viewfinder blits non-flat synthesized IMX708 preview with multiple gray shades" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = canvas4.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(canvas4);

    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    try std.testing.expect(cam.has_preview);
    _ = R.draw(&cam, &canvas);
    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);

    // Sample interior viewfinder rows and confirm > 4 distinct 4-bit gray levels.
    var seen: [16]bool = @splat(false);
    var y: usize = 120;
    while (y < 1100) : (y += 32) {
        var x: usize = 60;
        while (x < 1000) : (x += 32) {
            const byte = buf[(y * 1072 + x) / 2];
            const g: u4 = if ((x & 1) == 0) @truncate(byte >> 4) else @truncate(byte & 0x0F);
            seen[g] = true;
        }
    }
    var distinct: usize = 0;
    for (seen) |v| {
        if (v) distinct += 1;
    }
    try std.testing.expect(distinct >= 5);
}
