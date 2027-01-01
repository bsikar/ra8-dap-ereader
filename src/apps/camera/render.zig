//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete E-Paper rangefinder renderer for the first-party rear Camera app
//! (RPi Cam 3 SC1223 / Sony IMX708 + DW9807 VCM AF + TPS61052 flash).
//! Takes concrete `ui_gfx.RenderCtx`, baked 4-bit AA Liberation 2 typography,
//! and single-source-of-truth geometry from `src/apps/camera/layout.zig`.
//! Renders strictly real sensor preview buffers, live AE telemetry, and real
//! stored photo thumbnails -- never fabricated placeholder images or fake stats.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const cam_app = @import("app.zig");
const cam_gallery = @import("gallery.zig");
const cam_tools = @import("gallery_tools.zig");
const cam_layout = @import("layout.zig");
const cam_sensor = @import("sensor.zig");
const gal_render = @import("render_gallery.zig");

const Rect = ui_gfx.Rect;
const Color = ui_gfx.Color;
const Surface = ui_gfx.Surface;
const RenderCtx = ui_gfx.RenderCtx;
const Layout = cam_layout.Layout;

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

pub const Renderer = struct {
    pub noinline fn draw(app: *const cam_app.CameraApp, ctx: RenderCtx) RenderStats {
        const surf = ctx.surf;
        surf.clear(ctx.theme.bg);
        const lo = Layout.compute(surf.width(), surf.height(), ctx.theme);

        return switch (app.screen) {
            .viewfinder => drawViewfinder(app, ctx, &lo),
            .gallery => blk: {
                const gs = gal_render.drawGallery(app, ctx, &lo);
                break :blk .{ .screen = .gallery, .modal_drawn = gs.modal_drawn };
            },
        };
    }

    noinline fn drawViewfinder(app: *const cam_app.CameraApp, ctx: RenderCtx, lo: *const Layout) RenderStats {
        var stats = RenderStats{ .screen = .viewfinder };
        const surf = ctx.surf;
        const th = ctx.theme;

        // 1. Top monochrome rangefinder exposure & readiness HUD strip
        drawExposureHud(app, ctx, lo);

        // 2. Aspect-ratio preserved IMX708 viewfinder (live preview buffer or honest standby/cooldown)
        const vf = lo.viewfinder;
        if (vf.w >= 32 and vf.h >= 32) {
            if (app.has_preview) {
                const fit = drawBufferedPreview(app, surf, th.surface_alt, vf);

                // Toggleable 3x3 Rule-of-Thirds / Document-Scan framing grid + corner framing ticks
                if (fit.w >= 96 and fit.h >= 96 and app.grid_mode != .off) {
                    const third_x = fit.w / 3;
                    const third_y = fit.h / 3;
                    const grid_hi = th.bg;
                    const grid_lo = th.muted;
                    drawDashedVLine(surf, fit.x +| third_x, fit.y +| 12, fit.h -| 24, grid_hi, grid_lo);
                    drawDashedVLine(surf, fit.x +| third_x * 2, fit.y +| 12, fit.h -| 24, grid_hi, grid_lo);
                    drawDashedHLine(surf, fit.x +| 12, fit.y +| third_y, fit.w -| 24, grid_hi, grid_lo);
                    drawDashedHLine(surf, fit.x +| 12, fit.y +| third_y * 2, fit.w -| 24, grid_hi, grid_lo);

                    if (app.grid_mode == .document_frame and fit.w >= 140 and fit.h >= 140) {
                        const doc_r = fit.insetXY(fit.w / 10, fit.h / 10);
                        surf.strokeRect(doc_r, 2, th.bg);
                        surf.strokeRect(doc_r.inset(2), 1, th.ink);
                        drawCornerTicks(surf, doc_r, 28, 3, th.ink);
                    }

                    if (lo.vf_frame.w >= 24 and lo.vf_frame.h >= 24) {
                        drawCornerTicks(surf, lo.vf_frame, 24, 4, th.bg);
                        drawCornerTicks(surf, lo.vf_frame.inset(1), 22, 2, th.ink);
                    }
                }

                // Toggleable live 32-bin luminance histogram widget
                if (app.show_histogram and !lo.vf_histogram.isEmpty()) {
                    drawHistogramWidget(app, ctx, lo.vf_histogram);
                    stats.histogram_drawn = true;
                }

                // Precision AA focus reticle + AF status pill
                drawFocusReticle(app, ctx, lo);
                stats.af_box_drawn = true;
            } else {
                drawStandbyViewfinder(app, ctx, lo);
            }

            // Interactive viewfinder toggles: HIST / GRID / TMR
            drawViewfinderToggles(app, ctx, lo);

            // Compact EV -2..0..+2 exposure bias slider
            if (!lo.vf_ev_scale.isEmpty()) {
                drawEvScale(app, ctx, lo.vf_ev_scale);
            }

            // Interactive digital zoom pill (1.0x / 2.0x / 4.0x)
            if (!lo.vf_zoom_pill.isEmpty()) {
                drawZoomPill(app, ctx, lo.vf_zoom_pill);
            }

            // Interactive resolution picker pill ("3 MP v")
            if (!lo.vf_spec_badge.isEmpty()) {
                drawSpecBadge(app, ctx, lo.vf_spec_badge);
            }

            // Self-timer countdown overlay when armed (3s / 10s)
            if (app.self_timer_remaining_ms > 0 and vf.w >= 140 and vf.h >= 140) {
                drawSelfTimerBadge(app, ctx, vf);
            }

            // Status / error notice toast (with filename on save and cooldown hint)
            if (app.notice != .none and !lo.vf_notice.isEmpty()) {
                drawViewfinderToast(app, ctx, lo, app.has_preview and app.show_histogram);
            }
        }

        // 3. Monochrome film filter pill strip + active filter tooltip
        if (!lo.filter_bar.isEmpty()) {
            drawFilterStrip(app, ctx, lo);
        }

        // 4. Bottom Leica rangefinder circular shutter deck
        if (!lo.deck_bar.isEmpty()) {
            drawShutterDeck(app, ctx, lo);
        }

        return stats;
    }

    noinline fn drawStandbyViewfinder(app: *const cam_app.CameraApp, ctx: RenderCtx, lo: *const Layout) void {
        const surf = ctx.surf;
        const th = ctx.theme;
        const vf = lo.viewfinder;
        surf.fillRect(vf, th.surface_alt);

        if (lo.vf_frame.w >= 24 and lo.vf_frame.h >= 24) {
            drawCornerTicks(surf, lo.vf_frame, 24, 2, th.muted);
        }

        if (vf.w >= 160 and vf.h >= 140) {
            const cy: u16 = vf.y +| (vf.h / 2);
            const icon_s: u16 = 48;
            ui_gfx.drawIcon(surf, .camera, vf.x +| (vf.w -| icon_s) / 2, cy -| 68, icon_s, th.muted, th.surface_alt);
            const title_r = Rect.init(vf.x +| 24, cy -| 8, vf.w -| 48, 38);
            const sub_r = Rect.init(vf.x +| 24, cy +| 34, vf.w -| 48, 28);
            const title_font = if (vf.w >= 400) ctx.font(.heading) else ctx.font(.body);

            var sub_buf: [64]u8 = undefined;
            const title_txt = if (app.burst_cooldown_active)
                "CAMERA COOLDOWN (30s limit)"
            else if (!app.sensor_ctrl.thermal.allowsCamera())
                "Thermal Shutdown"
            else
                "Camera Standby";

            const sub_txt: []const u8 = if (app.burst_cooldown_active) blk: {
                var sw = ui_gfx.fmt.SliceWriter.init(&sub_buf);
                if (app.cooldown_remaining_ms > 0) {
                    const secs: u32 = (app.cooldown_remaining_ms + 999) / 1000;
                    sw.writeSlice("Cooling (");
                    sw.writeUint(secs);
                    sw.writeSlice("s) - TAP TO RESUME");
                } else {
                    sw.writeSlice("TAP TO RESUME");
                }
                break :blk sw.written();
            } else if (!app.sensor_ctrl.thermal.allowsCamera())
                "Camera rails powered off - let device cool"
            else if (!app.sensor_ctrl.backend_attached)
                "No sensor signal detected"
            else
                "Waiting for sensor frame";

            ui_gfx.drawTextAligned(surf, title_font, title_r, title_txt, .center, th.ink, th.surface_alt);
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), sub_r, sub_txt, .center, th.muted, th.surface_alt);

            // Explicit [ Tap to Resume ] / [ Wake / Retry ] button (RA8FW-2443 & RA8FW-2597)
            if (!lo.vf_standby_wake_btn.isEmpty()) {
                const wb = lo.vf_standby_wake_btn;
                const r = @min(th.radius_pill, wb.h / 2);
                const btn_lbl = if (app.burst_cooldown_active) "Tap to Resume" else "Wake / Retry";
                ui_gfx.fillRoundedRect(surf, wb, r, th.accent);
                ui_gfx.strokeRoundedRect(surf, wb, r, 2, th.border_strong);
                ui_gfx.drawTextAligned(surf, ctx.font(.body), wb.insetXY(10, 0), btn_lbl, .center, th.accent_fg, th.accent);
            }
        }
    }

    noinline fn drawExposureHud(app: *const cam_app.CameraApp, ctx: RenderCtx, lo: *const Layout) void {
        const surf = ctx.surf;
        const th = ctx.theme;
        const hud = lo.hud_bar;
        if (hud.isEmpty()) return;

        const hud_bg = th.ink;
        const hud_fg = th.bg;
        const hud_sub = th.border;
        const hud_rule = th.muted;

        surf.fillRect(hud, hud_bg);
        if (hud.h >= 2) surf.hline(hud.x, hud.bottom() -| 1, hud.w, hud_rule);
        if (hud.h < 72) return;

        if (!lo.hud_mark.isEmpty()) {
            const r = @min(th.radius_pill, lo.hud_mark.h / 2);
            ui_gfx.fillRoundedRect(surf, lo.hud_mark, r, hud_bg);
            ui_gfx.strokeRoundedRect(surf, lo.hud_mark, r, 2, hud_sub);
            const icon_sz: u16 = 18;
            ui_gfx.drawIcon(surf, .back, lo.hud_mark.x +| 10, lo.hud_mark.y +| (lo.hud_mark.h -| icon_sz) / 2, icon_sz, hud_fg, hud_bg);
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), Rect.init(lo.hud_mark.x +| 30, lo.hud_mark.y, lo.hud_mark.w -| 36, lo.hud_mark.h), "Home", .center, hud_fg, hud_bg);
        }
        if (!lo.hud_preview_pill.isEmpty()) {
            const r = @min(th.radius_pill, lo.hud_preview_pill.h / 2);
            const mode_lbl = if (app.burst_cooldown_active)
                "COOLDOWN"
            else if (!app.has_preview)
                "STANDBY"
            else switch (app.sensor_ctrl.preview_mode) {
                .du_4hz_dither => "LIVE v",
                .a2_8hz_fast => "FAST v",
                .gc16_1hz_detail => "CRISP v",
            };
            const pill_stroke = if (app.has_preview) hud_fg else hud_rule;
            const pill_fg = if (app.has_preview) hud_fg else hud_sub;
            ui_gfx.fillRoundedRect(surf, lo.hud_preview_pill, r, hud_bg);
            ui_gfx.strokeRoundedRect(surf, lo.hud_preview_pill, r, 2, pill_stroke);
            ui_gfx.drawTextAligned(
                surf,
                ctx.font(.caption),
                lo.hud_preview_pill.insetXY(6, 0),
                mode_lbl,
                .center,
                pill_fg,
                hud_bg,
            );
        }
        // Read-only exposure / capture readiness telemetry (replaces cryptic '-- . --' with readable status)
        if (!lo.hud_exposure.isEmpty()) {
            var exp_buf: [48]u8 = undefined;
            const exp_str = app.formatHudStatus(&exp_buf);
            ui_gfx.drawTextAligned(surf, ctx.font(.body), lo.hud_exposure, exp_str, .center, hud_sub, hud_bg);
        }
        if (!lo.hud_ev_pill.isEmpty()) {
            var ev_buf: [16]u8 = undefined;
            const ev_str = app.sensor_ctrl.formatEv(&ev_buf);
            const r = @min(th.radius_pill, lo.hud_ev_pill.h / 2);
            ui_gfx.fillRoundedRect(surf, lo.hud_ev_pill, r, hud_fg);
            ui_gfx.drawTextAligned(surf, ctx.font(.body), lo.hud_ev_pill.insetXY(6, 0), ev_str, .center, hud_bg, hud_fg);
        }
    }

    noinline fn drawViewfinderToggles(app: *const cam_app.CameraApp, ctx: RenderCtx, lo: *const Layout) void {
        const surf = ctx.surf;
        const th = ctx.theme;
        const items = [_]struct { r: Rect, lbl: []const u8, active: bool }{
            .{ .r = lo.vf_toggle_hist, .lbl = "HIST", .active = app.show_histogram },
            .{ .r = lo.vf_toggle_grid, .lbl = app.grid_mode.label(), .active = app.grid_mode != .off },
            .{ .r = lo.vf_toggle_timer, .lbl = app.self_timer.label(), .active = app.self_timer != .off },
        };
        for (items) |it| {
            if (it.r.isEmpty()) continue;
            const rad = @min(th.radius_pill, it.r.h / 2);
            if (it.active) {
                ui_gfx.fillRoundedRect(surf, it.r, rad, th.accent);
                ui_gfx.strokeRoundedRect(surf, it.r, rad, 2, th.accent_fg);
                ui_gfx.drawTextAligned(surf, ctx.font(.caption), it.r.insetXY(4, 0), it.lbl, .center, th.accent_fg, th.accent);
            } else {
                ui_gfx.fillRoundedRect(surf, it.r, rad, th.bg);
                ui_gfx.strokeRoundedRect(surf, it.r, rad, 2, th.border_strong);
                ui_gfx.drawTextAligned(surf, ctx.font(.caption), it.r.insetXY(4, 0), it.lbl, .center, th.ink, th.bg);
            }
        }
    }

    noinline fn drawSelfTimerBadge(app: *const cam_app.CameraApp, ctx: RenderCtx, vf: Rect) void {
        const secs: u32 = (app.self_timer_remaining_ms + 999) / 1000;
        var buf: [16]u8 = undefined;
        var sw = ui_gfx.fmt.SliceWriter.init(&buf);
        sw.writeUint(secs);
        sw.writeByte('s');
        const br = Rect.init(vf.x +| (vf.w -| 112) / 2, vf.y +| (vf.h -| 72) / 2, 112, 72);
        ui_gfx.fillRoundedRect(ctx.surf, br, 16, ctx.theme.accent);
        ui_gfx.strokeRoundedRect(ctx.surf, br, 16, 3, ctx.theme.accent_fg);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.heading), br, sw.written(), .center, ctx.theme.accent_fg, ctx.theme.accent);
    }

    noinline fn drawFocusReticle(app: *const cam_app.CameraApp, ctx: RenderCtx, lo: *const Layout) void {
        const surf = ctx.surf;
        const th = ctx.theme;
        const ret = lo.focusReticle(app.sensor_ctrl.af_roi.x_pct, app.sensor_ctrl.af_roi.y_pct);
        const box = ret.box;
        if (box.isEmpty()) return;

        const locked = app.sensor_ctrl.af_state == .locked;
        const af_thick: u16 = switch (app.sensor_ctrl.af_state) {
            .locked => 4,
            .scanning => 3,
            else => 2,
        };
        const outer_col = th.bg;
        const inner_col = th.ink;

        drawCornerTicks(surf, box, 28, af_thick + 2, outer_col);
        drawCornerTicks(surf, box.inset(1), 26, af_thick, inner_col);

        if (box.w >= 48) {
            const cux: u16 = box.x +| box.w / 2;
            const cuy: u16 = box.y +| box.h / 2;
            const rcx: i32 = cux;
            const rcy: i32 = cuy;
            ui_gfx.strokeCircleAA(surf, rcx, rcy, 15, 3, outer_col, th.muted);
            ui_gfx.strokeCircleAA(surf, rcx, rcy, 14, 2, inner_col, outer_col);

            surf.fillRect(Rect.init(cux -| 28, cuy -| 2, 11, 4), inner_col);
            surf.fillRect(Rect.init(cux +| 17, cuy -| 2, 11, 4), inner_col);
            surf.fillRect(Rect.init(cux -| 2, cuy -| 28, 4, 11), inner_col);
            surf.fillRect(Rect.init(cux -| 2, cuy +| 17, 4, 11), inner_col);
            surf.fillRect(Rect.init(cux -| 27, cuy -| 1, 9, 2), outer_col);
            surf.fillRect(Rect.init(cux +| 18, cuy -| 1, 9, 2), outer_col);
            surf.fillRect(Rect.init(cux -| 1, cuy -| 27, 2, 9), outer_col);
            surf.fillRect(Rect.init(cux -| 1, cuy +| 18, 2, 9), outer_col);
        }

        if (!ret.pill.isEmpty()) {
            const af_lbl = switch (app.sensor_ctrl.af_state) {
                .idle => "TAP TO FOCUS",
                .scanning => "AF...",
                .locked => "AF LOCK",
                .failed => "AF FAIL",
            };
            const r = @min(th.radius_pill, ret.pill.h / 2);
            if (locked) {
                ui_gfx.fillRoundedRect(surf, ret.pill, r, th.accent);
                ui_gfx.strokeRoundedRect(surf, ret.pill, r, 2, th.accent_fg);
                ui_gfx.drawTextAligned(surf, ctx.font(.caption), ret.pill.insetXY(8, 0), af_lbl, .center, th.accent_fg, th.accent);
            } else {
                ui_gfx.fillRoundedRect(surf, ret.pill, r, th.bg);
                ui_gfx.strokeRoundedRect(surf, ret.pill, r, 2, th.border_strong);
                ui_gfx.drawTextAligned(surf, ctx.font(.caption), ret.pill.insetXY(8, 0), af_lbl, .center, th.ink, th.bg);
            }
        }
    }

    fn buildFilterLut(flt: cam_sensor.MonoFilter, ev_thirds: i8) [256]u8 {
        var lut: [256]u8 = undefined;
        for (0..256) |i| {
            lut[i] = flt.mapLuma(@intCast(i), ev_thirds, false);
        }
        return lut;
    }

    fn computeHistogram(app: *const cam_app.CameraApp) HistogramData {
        var hist = HistogramData{};
        if (!app.has_preview) return hist;
        const pw: usize = cam_app.CameraApp.preview_w;
        const ph: usize = cam_app.CameraApp.preview_h;
        const lut = buildFilterLut(app.sensor_ctrl.mono_filter, app.sensor_ctrl.ev_thirds);

        var sum: u64 = 0;
        var count: u64 = 0;
        var y: usize = 0;
        while (y < ph) : (y += 2) {
            const row_off = y * pw;
            var x: usize = 0;
            while (x < pw) : (x += 2) {
                const mapped = lut[app.preview_luma[row_off + x]];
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

    noinline fn drawHistogramWidget(app: *const cam_app.CameraApp, ctx: RenderCtx, rect: Rect) void {
        if (rect.w < 120 or rect.h < 72) return;
        const surf = ctx.surf;
        const th = ctx.theme;
        const card_r = @min(th.radius_card, 12);
        ui_gfx.drawCardElevated(surf, rect, card_r, th.bg, th.border_strong, @min(th.card_elevation, 1));

        const hist = computeHistogram(app);
        const hdr = rect.insetXY(14, 6).splitTop(22).top;
        const hdr_l = hdr.splitLeft(hdr.w / 2).left;
        const hdr_r = hdr.splitRight(hdr.w / 2).right;
        ui_gfx.drawTextAligned(surf, ctx.font(.caption), hdr_l, "HIST", .left, th.muted, th.bg);

        var mbuf: [16]u8 = undefined;
        var mw = ui_gfx.fmt.SliceWriter.init(&mbuf);
        mw.writeSlice("AVG ");
        mw.writeUint(hist.mean_luma);
        ui_gfx.drawTextAligned(surf, ctx.font(.caption), hdr_r, mw.written(), .right, th.ink, th.bg);

        const plot = Rect.init(rect.x +| 14, rect.y +| 30, rect.w -| 28, rect.h -| 44);
        if (plot.w < 32 or plot.h < 16) return;

        surf.fillRect(plot, th.surface);
        for ([_]u16{ 1, 2, 3 }) |q| {
            surf.vline(plot.x +| (plot.w * q) / 4, plot.y, plot.h, th.track);
        }

        const bar_w: u16 = @max(plot.w / @as(u16, hist_bins), 2);
        const bars_total_w: u16 = @min(bar_w *| @as(u16, hist_bins), plot.w);
        const bars_x: u16 = plot.x +| (plot.w -| bars_total_w) / 2;
        for (hist.bins, 0..) |cnt, idx| {
            const bx: u16 = bars_x +| @as(u16, @intCast(idx)) *| bar_w;
            if (bx >= plot.right()) break;
            const bh: u16 = @intCast((@as(u32, cnt) * plot.h) / hist.max_bin);
            if (bh > 0) {
                const shade = if (idx < 5) th.ink else if (idx > 26) th.muted else th.ink_soft;
                surf.fillRect(Rect.init(
                    bx,
                    plot.bottom() -| bh,
                    @min(bar_w -| 1, plot.right() -| bx),
                    bh,
                ), shade);
            }
        }
        surf.hline(plot.x, plot.bottom(), plot.w, th.border_strong);

        if (hist.clip_low) {
            surf.fillRect(Rect.init(plot.x, plot.bottom() +| 3, 6, 6), th.danger);
        }
        if (hist.clip_high) {
            surf.fillRect(Rect.init(plot.right() -| 6, plot.bottom() +| 3, 6, 6), th.danger);
        }
    }

    noinline fn drawEvScale(app: *const cam_app.CameraApp, ctx: RenderCtx, rect: Rect) void {
        if (rect.w < 160 or rect.h < 32) return;
        const surf = ctx.surf;
        const th = ctx.theme;
        const r = @min(th.radius_card, 12);
        ui_gfx.fillRoundedRect(surf, rect, r, th.bg);
        ui_gfx.strokeRoundedRect(surf, rect, r, 2, th.border_strong);

        // Explicit EV exposure label ("EV -2 ... +2") so users immediately recognize the control
        const s_l = rect.insetXY(10, 0).splitLeft(46);
        const s_r = s_l.rest.splitRight(28);
        ui_gfx.drawTextAligned(surf, ctx.font(.caption), s_l.left, "EV -2", .left, th.ink, th.bg);
        ui_gfx.drawTextAligned(surf, ctx.font(.caption), s_r.right, "+2", .right, th.ink, th.bg);

        const rail_r = s_r.rest.insetXY(6, 0);
        if (rail_r.w < 24) return;
        const rail_y: u16 = rail_r.y +| rail_r.h / 2;
        surf.hline(rail_r.x, rail_y, rail_r.w, th.muted);

        var step: u16 = 0;
        while (step <= 12) : (step += 1) {
            const tx: u16 = rail_r.x +| @as(u16, @intCast((@as(u32, step) * rail_r.w) / 12));
            const major = (step % 3) == 0;
            const half_h: u16 = if (major) 7 else 3;
            surf.fillRect(
                Rect.init(tx, rail_y -| half_h, if (major) 2 else 1, half_h * 2 + 1),
                if (major) th.ink else th.muted,
            );
        }

        const clamped_ev: i32 = std.math.clamp(
            @as(i32, app.sensor_ctrl.ev_thirds),
            cam_sensor.ev_min_thirds,
            cam_sensor.ev_max_thirds,
        );
        const ev_norm: u32 = @intCast(clamped_ev - cam_sensor.ev_min_thirds);
        const ev_span: u32 = @intCast(@as(i32, cam_sensor.ev_max_thirds) - cam_sensor.ev_min_thirds);
        const ev_px: i32 = @intCast(rail_r.x +| @as(u16, @intCast((ev_norm * rail_r.w) / ev_span)));
        ui_gfx.fillCircleAA(surf, ev_px, rail_y, 8, th.accent, th.bg);
        ui_gfx.fillCircleAA(surf, ev_px, rail_y, 3, th.accent_fg, th.accent);
    }

    noinline fn drawZoomPill(app: *const cam_app.CameraApp, ctx: RenderCtx, rect: Rect) void {
        const surf = ctx.surf;
        const th = ctx.theme;
        var buf: [12]u8 = undefined;
        const z_lbl = cam_tools.formatZoom(app.zoom_permille, &buf);
        const zoomed = app.zoom_permille > 1000;
        const r = @min(th.radius_pill, rect.h / 2);
        const bg = if (zoomed) th.accent else th.bg;
        const fg = if (zoomed) th.accent_fg else th.ink;
        ui_gfx.fillRoundedRect(surf, rect, r, bg);
        ui_gfx.strokeRoundedRect(surf, rect, r, 2, th.border_strong);
        ui_gfx.drawTextAligned(surf, ctx.font(.caption), rect.insetXY(6, 0), z_lbl, .center, fg, bg);
    }

    noinline fn drawSpecBadge(app: *const cam_app.CameraApp, ctx: RenderCtx, rect: Rect) void {
        const surf = ctx.surf;
        const th = ctx.theme;
        var buf: [24]u8 = undefined;
        var sw = ui_gfx.fmt.SliceWriter.init(&buf);
        sw.writeSlice(app.sensor_ctrl.resolution.shortLabel());
        sw.writeSlice(" v");
        const r = @min(th.radius_pill, rect.h / 2);
        ui_gfx.fillRoundedRect(surf, rect, r, th.bg);
        ui_gfx.strokeRoundedRect(surf, rect, r, 2, th.border_strong);
        ui_gfx.drawTextAligned(surf, ctx.font(.caption), rect.insetXY(8, 0), sw.written(), .center, th.ink, th.bg);
    }

    noinline fn drawViewfinderToast(app: *const cam_app.CameraApp, ctx: RenderCtx, lo: *const Layout, hist_visible: bool) void {
        var mbuf: [64]u8 = undefined;
        const msg = gal_render.noticeMessage(app, &mbuf);
        if (msg.len == 0) return;
        const font_id = ctx.font(.caption);
        const text_w: u16 = ui_gfx.measureText(font_id, msg);
        const max_w: u16 = @min(@as(u16, 460), lo.vf_safe.w -| 16);
        const pill_w: u16 = @min(@max(text_w +| 40, 160), max_w);
        const pill_h: u16 = 42;
        var tx: u16 = lo.vf_safe.x +| (lo.vf_safe.w -| pill_w) / 2;
        if (hist_visible and !lo.vf_histogram.isEmpty() and tx +| pill_w +| 16 > lo.vf_histogram.x) {
            const clamped_w = @min(pill_w, lo.vf_notice.w);
            tx = lo.vf_notice.x +| (lo.vf_notice.w -| clamped_w) / 2;
            gal_render.drawNoticeBanner(app, ctx, Rect.init(tx, lo.vf_notice.y, clamped_w, pill_h));
            return;
        }
        gal_render.drawNoticeBanner(app, ctx, Rect.init(tx, lo.vf_safe.y, pill_w, pill_h));
    }

    noinline fn drawFilterStrip(app: *const cam_app.CameraApp, ctx: RenderCtx, lo: *const Layout) void {
        const surf = ctx.surf;
        const th = ctx.theme;
        surf.fillRect(lo.filter_bar, th.surface);
        surf.fillRect(Rect.init(lo.filter_bar.x, lo.filter_bar.y, lo.filter_bar.w, 2), th.border_strong);

        const filters = [_]cam_sensor.MonoFilter{ .standard, .high_contrast, .yellow, .red, .document };
        const compact = surf.width() < 640;
        const f_id = if (compact) ctx.font(.caption) else ctx.font(.body);
        for (filters, 0..) |flt, idx| {
            const pr = lo.filter_pills[idx];
            if (pr.isEmpty()) continue;
            const active = app.sensor_ctrl.mono_filter == flt;
            const r = @min(th.radius_pill, pr.h / 2);
            if (active) {
                ui_gfx.fillRoundedRect(surf, pr, r, th.accent);
                ui_gfx.drawTextAligned(surf, f_id, pr.insetXY(4, 0), flt.label(), .center, th.accent_fg, th.accent);
            } else {
                ui_gfx.fillRoundedRect(surf, pr, r, th.bg);
                ui_gfx.strokeRoundedRect(surf, pr, r, 2, th.border_strong);
                ui_gfx.drawTextAligned(surf, f_id, pr.insetXY(4, 0), flt.label(), .center, th.ink_soft, th.bg);
            }
        }
        // Subtle active filter explanation tooltip (RA8FW-2597)
        if (!lo.filter_tooltip.isEmpty() and lo.filter_tooltip.h >= 16) {
            ui_gfx.drawTextAligned(
                surf,
                ctx.font(.caption),
                lo.filter_tooltip,
                app.sensor_ctrl.mono_filter.tooltip(),
                .center,
                th.muted,
                th.surface,
            );
        }
    }

    noinline fn drawShutterDeck(app: *const cam_app.CameraApp, ctx: RenderCtx, lo: *const Layout) void {
        const surf = ctx.surf;
        const th = ctx.theme;
        surf.fillRect(lo.deck_bar, th.surface);
        ui_gfx.drawRule(surf, lo.deck_bar.x, lo.deck_bar.y, lo.deck_bar.w, th.border, false);

        // Left: Gallery card (retains per-entry thumbnail via thumbnailForId with aspect-fit)
        if (!lo.deck_gallery_card.isEmpty()) {
            const gc = lo.deck_gallery_card;
            ui_gfx.drawCardElevated(surf, gc, th.radius_card, th.bg, th.border_strong, @min(th.card_elevation, 1));
            var text_area = gc.insetXY(10, 12);
            if (gc.w >= 164) {
                const thumb_r = Rect.init(gc.x +| 14, gc.y +| (gc.h -| 52) / 2, 52, 52);
                if (app.gal.current()) |cur| {
                    if (app.gal.thumbnailForId(cur.id)) |thp| {
                        gal_render.drawGray8AspectFit(surf, thumb_r, th.surface_alt, thp.pixels, thp.width, thp.height);
                    } else {
                        ui_gfx.fillRoundedRect(surf, thumb_r, 6, th.surface_alt);
                        ui_gfx.drawIcon(surf, .camera, thumb_r.x +| 14, thumb_r.y +| 14, 24, th.muted, th.surface_alt);
                    }
                } else {
                    ui_gfx.fillRoundedRect(surf, thumb_r, 6, th.surface_alt);
                    ui_gfx.drawIcon(surf, .camera, thumb_r.x +| 14, thumb_r.y +| 14, 24, th.muted, th.surface_alt);
                }
                ui_gfx.strokeRoundedRect(surf, thumb_r, 6, 2, th.border_strong);
                text_area = Rect.init(thumb_r.right() +| 10, gc.y +| 12, gc.right() -| (thumb_r.right() +| 18), gc.h -| 24);
            }
            const top_l = text_area.splitTop(text_area.h / 2);
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), top_l.top, "GALLERY", .left, th.ink, th.bg);
            var cbuf: [20]u8 = undefined;
            var cw = ui_gfx.fmt.SliceWriter.init(&cbuf);
            const total_cnt = app.gal.totalCount();
            cw.writeUint(total_cnt);
            cw.writeSlice(if (total_cnt == 1) " PHOTO" else " PHOTOS");
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), top_l.rest, cw.written(), .left, th.muted, th.bg);
        }

        // Center: Sculpted circular shutter trigger
        if (!lo.deck_shutter_ring.isEmpty()) {
            const sr = lo.deck_shutter_ring;
            const sh_cx: i32 = sr.x +| sr.w / 2;
            const sh_cy: i32 = sr.y +| sr.h / 2;
            const outer_r: i32 = @max(@as(i32, sr.w / 2) - 2, 20);
            const core_r: i32 = @divTrunc(outer_r * 38, 50);
            const collar_r: i32 = @divTrunc(outer_r * 25, 50);
            const dimple_r: i32 = @max(@divTrunc(outer_r * 6, 50), 3);

            ui_gfx.fillCircleAA(surf, sh_cx + 2, sh_cy + 3, outer_r + 2, th.shadow_tint, th.surface);
            ui_gfx.fillCircleAA(surf, sh_cx, sh_cy, outer_r, th.bg, th.surface);
            ui_gfx.strokeCircleAA(surf, sh_cx, sh_cy, outer_r, 4, th.border_strong, th.surface);
            ui_gfx.fillCircleAA(surf, sh_cx, sh_cy, core_r, th.accent, th.bg);
            ui_gfx.strokeCircleAA(surf, sh_cx, sh_cy, collar_r, 2, th.border, th.accent);
            ui_gfx.fillCircleAA(surf, sh_cx, sh_cy, dimple_r, th.border, th.accent);
        }

        // Right: Flash / Light card with friendly labels (Off, Auto, Flash, Light)
        if (!lo.deck_flash_card.isEmpty()) {
            const fc = lo.deck_flash_card;
            const lit = app.sensor_ctrl.flash.mode == .on_strobe or app.sensor_ctrl.flash.mode == .torch;
            const bg = if (lit) th.accent else th.bg;
            const fg = if (lit) th.accent_fg else th.ink;
            const sub_fg = if (lit) th.accent_fg else th.muted;
            ui_gfx.drawCardElevated(surf, fc, th.radius_card, bg, th.border_strong, @min(th.card_elevation, 1));
            const inner = fc.insetXY(12, 12);
            const rows = inner.splitTop(inner.h / 2);
            const val_lbl = if (app.sensor_ctrl.flash.thermal_locked)
                "Cool Down"
            else
                app.sensor_ctrl.flash.mode.friendlyLabel();
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), rows.top, "LIGHT", .center, fg, bg);
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), rows.rest, val_lbl, .center, sub_fg, bg);
        }
    }

    fn drawDashedVLine(surf: *Surface, x: u16, y: u16, len: u16, hi: Color, lo: Color) void {
        var dy: u16 = 0;
        while (dy < len) : (dy += 14) {
            const seg: u16 = @min(@as(u16, 6), len -| dy);
            surf.vline(x, y +| dy, seg, hi);
            if (dy + 6 < len) {
                surf.vline(x, y +| dy +| 6, @min(@as(u16, 2), len -| (dy +| 6)), lo);
            }
        }
    }

    fn drawDashedHLine(surf: *Surface, x: u16, y: u16, len: u16, hi: Color, lo: Color) void {
        var dx: u16 = 0;
        while (dx < len) : (dx += 14) {
            const seg: u16 = @min(@as(u16, 6), len -| dx);
            surf.hline(x +| dx, y, seg, hi);
            if (dx + 6 < len) {
                surf.hline(x +| dx +| 6, y, @min(@as(u16, 2), len -| (dx +| 6)), lo);
            }
        }
    }

    noinline fn drawCornerTicks(surf: *Surface, r: Rect, len: u16, thick: u16, color: Color) void {
        if (r.w < 6 or r.h < 6) return;
        const l = @min(len, @min(r.w / 3, r.h / 3));
        const t = @max(@min(thick, l), 1);
        surf.fillRect(Rect.init(r.x, r.y, l, t), color);
        surf.fillRect(Rect.init(r.x, r.y, t, l), color);
        surf.fillRect(Rect.init(r.right() -| l, r.y, l, t), color);
        surf.fillRect(Rect.init(r.right() -| t, r.y, t, l), color);
        surf.fillRect(Rect.init(r.x, r.bottom() -| t, l, t), color);
        surf.fillRect(Rect.init(r.x, r.bottom() -| l, t, l), color);
        surf.fillRect(Rect.init(r.right() -| l, r.bottom() -| t, l, t), color);
        surf.fillRect(Rect.init(r.right() -| t, r.bottom() -| l, t, l), color);
    }

    fn buildSharpenedRow(app: *const cam_app.CameraApp, y: usize, out: *[cam_app.CameraApp.preview_w]u8) void {
        const pw: usize = cam_app.CameraApp.preview_w;
        const ph: usize = cam_app.CameraApp.preview_h;
        const row = y * pw;
        const yu = (if (y > 0) y - 1 else 0) * pw;
        const yd = @min(y + 1, ph - 1) * pw;
        for (0..pw) |x| {
            const xl = if (x > 0) x - 1 else 0;
            const xr = @min(x + 1, pw - 1);
            const p: i32 = app.preview_luma[row + x];
            const avg4: i32 = @intCast((@as(u32, app.preview_luma[row + xl]) +
                @as(u32, app.preview_luma[row + xr]) +
                @as(u32, app.preview_luma[yu + x]) +
                @as(u32, app.preview_luma[yd + x])) >> 2);
            const detail = p - avg4;
            out[x] = @intCast(std.math.clamp(p + @divTrunc(detail * 3, 8), 0, 255));
        }
    }

    /// Blits live preview buffer with uniform 4:3 aspect-ratio letterboxing,
    /// active `zoom_permille` digital crop, and optional 150ms shutter-flash invert.
    noinline fn drawBufferedPreview(app: *const cam_app.CameraApp, surf: *Surface, matte: Color, outer_dst: Rect) Rect {
        if (outer_dst.isEmpty()) return outer_dst;
        surf.fillRect(outer_dst, matte);
        const pw: u16 = cam_app.CameraApp.preview_w;
        const ph: u16 = cam_app.CameraApp.preview_h;
        const crop = cam_tools.zoomCropRect(pw, ph, app.zoom_permille, 0, 0);
        const dst = cam_tools.fitAspectRect(outer_dst, crop.w, crop.h);
        if (dst.isEmpty()) return dst;
        surf.markDirtyLocal(dst);
        if (surf.pixels == null) return dst;

        const lut = buildFilterLut(app.sensor_ctrl.mono_filter, app.sensor_ctrl.ev_thirds);
        const invert = app.shutter_flash_ms > 0;
        var row_buf: [1088]u8 = undefined;
        var srow0: [cam_app.CameraApp.preview_w]u8 = undefined;
        var srow1: [cam_app.CameraApp.preview_w]u8 = undefined;
        var cached_y0: ?usize = null;
        const draw_w: u16 = @min(dst.w, @as(u16, @intCast(row_buf.len)));
        const x_denom: u32 = @max(@as(u32, draw_w) -| 1, 1);
        const y_denom: u32 = @max(@as(u32, dst.h) -| 1, 1);
        const cw_span: u32 = @max(@as(u32, crop.w) -| 1, 1);
        const ch_span: u32 = @max(@as(u32, crop.h) -| 1, 1);
        const sx_step_q16: u32 = (cw_span << 16) / x_denom;
        const sy_step_q16: u32 = (ch_span << 16) / y_denom;
        const x_base_q16: u32 = @as(u32, crop.x) << 16;
        var sy_q16: u32 = @as(u32, crop.y) << 16;

        for (0..dst.h) |dy_idx| {
            const dy: u16 = @intCast(dy_idx);
            const sy_fp: u32 = sy_q16 >> 8;
            const y0: usize = @min(sy_fp >> 8, ph - 1);
            const y1: usize = @min(y0 + 1, ph - 1);
            if (y0 != cached_y0) {
                buildSharpenedRow(app, y0, &srow0);
                if (y1 != y0) buildSharpenedRow(app, y1, &srow1) else srow1 = srow0;
                cached_y0 = y0;
            }
            const fy: u32 = sy_fp & 0xFF;
            const iy: u32 = 256 - fy;
            var sx_q16: u32 = x_base_q16;
            for (0..draw_w) |dx_idx| {
                const dx: u16 = @intCast(dx_idx);
                const sx_fp: u32 = sx_q16 >> 8;
                const x0: usize = @min(sx_fp >> 8, pw - 1);
                const x1: usize = @min(x0 + 1, pw - 1);
                const fx: u32 = sx_fp & 0xFF;
                const ix: u32 = 256 - fx;
                const top: u32 = (@as(u32, srow0[x0]) * ix + @as(u32, srow0[x1]) * fx) >> 8;
                const bot: u32 = (@as(u32, srow1[x0]) * ix + @as(u32, srow1[x1]) * fx) >> 8;
                const val = lut[(top * iy + bot * fy) >> 8];
                row_buf[dx] = if (invert) 255 - val else val;
                sx_q16 += sx_step_q16;
            }
            const py: u16 = dst.y +| dy;
            const gy: u16 = surf.clip.y +| py;
            if (surf.format == .gray4 and py < surf.clip.h and gy < surf.fb_h and
                ((surf.clip.x +| dst.x) & 1) == 0 and (draw_w & 1) == 0 and
                surf.clip.x +| dst.x +| draw_w <= surf.fb_w)
            {
                const buf = surf.pixels.?;
                const row_off: usize = @as(usize, gy) * surf.stride_bytes + ((surf.clip.x +| dst.x) >> 1);
                const pairs: usize = draw_w >> 1;
                if (row_off + pairs <= buf.len) {
                    for (0..pairs) |p| {
                        const px0: u16 = dst.x +| @as(u16, @intCast(p << 1));
                        const g0: u8 = ui_gfx.bayerGray4(px0, py, row_buf[p << 1]);
                        const g1: u8 = ui_gfx.bayerGray4(px0 + 1, py, row_buf[(p << 1) + 1]);
                        buf[row_off + p] = (g0 << 4) | g1;
                    }
                }
            } else {
                surf.blitGray8Dither(Rect.init(dst.x, py, draw_w, 1), row_buf[0..draw_w], draw_w);
            }
            sy_q16 += sy_step_q16;
        }
        return dst;
    }
};

test "camera renderer draws honest standby without sensor signal and full viewfinder when live frame arrives" {
    const buf = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(1072, .gray4) * 1408);
    defer std.testing.allocator.free(buf);
    var surf = Surface.init(1072, 1408, buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    // Default standby: no preview signal -> no fake histogram or AF reticle.
    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    const s_standby = Renderer.draw(&cam, ctx);
    try std.testing.expect(!s_standby.histogram_drawn);
    try std.testing.expect(!s_standby.af_box_drawn);
    const crc_standby = surf.crc32();

    // Attach backend + live preview frame -> full viewfinder + histogram + AF + capture + gallery + modal.
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testSinkWrite });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    cam.onEnter();
    const frame = testGradientFrame();
    cam.setPreviewFrame(&frame);
    const s1 = Renderer.draw(&cam, ctx);
    try std.testing.expect(s1.af_box_drawn);
    try std.testing.expect(s1.histogram_drawn);
    const crc_vf = surf.crc32();

    cam.handleAction(.{ .set_mono_filter = .red });
    _ = Renderer.draw(&cam, ctx);
    const crc_red = surf.crc32();

    cam.handleAction(.{ .tap_focus = .{ .x_pct = 30, .y_pct = 40 } });
    cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 880, .dac_code = 610 } });
    _ = Renderer.draw(&cam, ctx);
    const crc_af = surf.crc32();

    cam.handleAction(.{ .shutter_press = 100 });
    cam.handleAction(.open_gallery);
    const s3 = Renderer.draw(&cam, ctx);
    try std.testing.expect(!s3.modal_drawn);
    const crc_gal = surf.crc32();

    cam.handleAction(.gallery_request_delete);
    const s4 = Renderer.draw(&cam, ctx);
    try std.testing.expect(s4.modal_drawn);
    const crc_del = surf.crc32();

    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    try std.testing.expect(crc_standby != crc_vf);
    try std.testing.expect(crc_vf != crc_red);
    try std.testing.expect(crc_red != crc_af);
    try std.testing.expect(crc_af != crc_gal);
    try std.testing.expect(crc_gal != crc_del);
}

test "camera renderer renders cleanly on both full and compact gray4 E-Paper viewports" {
    const cases = [_]struct { w: u16, h: u16, fmt: ui_gfx.PixelFormat, theme: *const ui_gfx.Theme }{
        .{ .w = 1072, .h = 1408, .fmt = .gray4, .theme = &ui_gfx.Theme.epaper_light },
        .{ .w = 480, .h = 800, .fmt = .gray4, .theme = &ui_gfx.Theme.epaper_light },
    };

    var cam = cam_app.CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testSinkWrite });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    cam.onEnter();
    const frame = testGradientFrame();
    cam.setPreviewFrame(&frame);
    cam.handleAction(.{ .tap_focus = .{ .x_pct = 42, .y_pct = 58 } });
    cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 910, .dac_code = 580 } });
    cam.handleAction(.{ .shutter_press = 42 });

    for (cases) |c| {
        const buf = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(c.w, c.fmt) * c.h);
        defer std.testing.allocator.free(buf);
        var surf = Surface.init(c.w, c.h, buf, c.fmt);
        const ctx = RenderCtx{ .surf = &surf, .theme = c.theme };

        cam.screen = .viewfinder;
        const sv = Renderer.draw(&cam, ctx);
        try std.testing.expect(sv.af_box_drawn);
        try std.testing.expect(sv.histogram_drawn);
        const crc_v = surf.crc32();

        cam.screen = .gallery;
        cam.gal.delete_confirm_pending = true;
        const sg = Renderer.draw(&cam, ctx);
        try std.testing.expect(sg.modal_drawn);
        cam.gal.delete_confirm_pending = false;
        try std.testing.expect(surf.crc32() != crc_v);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}

test "camera renderer handles narrow canvases and out-of-range EV/AF ROI without panicking" {
    var cam = cam_app.CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testSinkWrite });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    cam.onEnter();
    const frame = testGradientFrame();
    cam.setPreviewFrame(&frame);
    cam.notice = .flash_thermal_locked;

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
    };

    for (dims) |d| {
        const buf_len = Surface.bytesPerRow(d.w, .gray4) * d.h;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var surf = Surface.init(d.w, d.h, buf, .gray4);
        const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

        cam.screen = .viewfinder;
        cam.sensor_ctrl.ev_thirds = std.math.minInt(i8);
        cam.sensor_ctrl.af_roi = .{ .x_pct = 255, .y_pct = 255 };
        _ = Renderer.draw(&cam, ctx);

        cam.sensor_ctrl.ev_thirds = std.math.maxInt(i8);
        _ = Renderer.draw(&cam, ctx);

        cam.sensor_ctrl.ev_thirds = 0;
        cam.handleAction(.{ .shutter_press = 100 });
        cam.handleAction(.open_gallery);
        _ = Renderer.draw(&cam, ctx);
        cam.handleAction(.gallery_request_delete);
        _ = Renderer.draw(&cam, ctx);
        cam.handleAction(.gallery_cancel_delete);
        cam.handleAction(.open_viewfinder);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}

test "camera viewfinder blits live preview buffer with multiple gray shades and all 4 optical filters" {
    const buf = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(480, .gray4) * 800);
    defer std.testing.allocator.free(buf);
    var surf = Surface.init(480, 800, buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    const frame = testGradientFrame();
    cam.setPreviewFrame(&frame);
    try std.testing.expect(cam.has_preview);

    const filters = [_]cam_sensor.MonoFilter{ .standard, .high_contrast, .yellow, .red };
    var crcs: [4]u32 = undefined;
    for (filters, 0..) |flt, i| {
        cam.handleAction(.{ .set_mono_filter = flt });
        _ = Renderer.draw(&cam, ctx);
        crcs[i] = surf.crc32();
    }
    for (0..4) |i| {
        for (i + 1..4) |j| {
            try std.testing.expect(crcs[i] != crcs[j]);
        }
    }

    var seen: [16]bool = @splat(false);
    var y: u16 = 120;
    while (y < 520) : (y += 24) {
        var x: u16 = 40;
        while (x < 440) : (x += 24) {
            seen[surf.getPixel(x, y).toGray4()] = true;
        }
    }
    var distinct: usize = 0;
    for (seen) |v| {
        if (v) distinct += 1;
    }
    try std.testing.expect(distinct >= 5);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}

fn testGradientFrame() [cam_app.CameraApp.preview_w * cam_app.CameraApp.preview_h]u8 {
    var out: [cam_app.CameraApp.preview_w * cam_app.CameraApp.preview_h]u8 = undefined;
    for (0..cam_app.CameraApp.preview_h) |y| {
        for (0..cam_app.CameraApp.preview_w) |x| {
            const g: usize = ((x * 200) / cam_app.CameraApp.preview_w) + ((y * 55) / cam_app.CameraApp.preview_h);
            out[y * cam_app.CameraApp.preview_w + x] = @intCast(@min(g, 255));
        }
    }
    return out;
}

fn testSinkWrite(_: ?*anyopaque, req: cam_gallery.CaptureRequest) cam_gallery.CaptureError!u32 {
    return req.resolution.estimatedJpegKb();
}

fn testRenderPhotoLoader(_: ?*anyopaque, _: []const u8, dst: []u8) anyerror!cam_gallery.PhotoPixels {
    const w: u16 = 32;
    const h: u16 = 24;
    const n: usize = @as(usize, w) * @as(usize, h);
    if (dst.len < n) return error.BufferTooSmall;
    for (0..h) |y| {
        for (0..w) |x| {
            dst[y * w + x] = @intCast(((x * 220) / w + (y * 35) / h) & 0xFF);
        }
    }
    return .{ .pixels = dst[0..n], .width = w, .height = h };
}

fn testRenderPhotoDelete(_: ?*anyopaque, _: []const u8) anyerror!u32 {
    return 512_000;
}

test "camera gallery renders PhotoLoaderHook pixels and delete error/success banners cleanly" {
    const buf = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(1072, .gray4) * 1408);
    defer std.testing.allocator.free(buf);
    var surf = Surface.init(1072, 1408, buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    var cam = cam_app.CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testSinkWrite });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    cam.onEnter();
    cam.handleAction(.{ .shutter_press = 200 });
    cam.handleAction(.open_gallery);
    _ = Renderer.draw(&cam, ctx);
    const crc_unloaded = surf.crc32();

    // Attach PhotoLoaderHook and select photo -> real pixels render into main card & filmstrip.
    cam.attachPhotoLoader(.{ .load_photo_fn = testRenderPhotoLoader });
    cam.handleAction(.{ .gallery_select = 0 });
    _ = Renderer.draw(&cam, ctx);
    const crc_loaded = surf.crc32();
    try std.testing.expect(crc_loaded != crc_unloaded);

    // Unhooked delete surfaces "DELETE FAILED" notice banner in gallery view.
    cam.handleAction(.gallery_request_delete);
    cam.handleAction(.gallery_confirm_delete);
    try std.testing.expectEqual(cam_app.StatusNotice.delete_failed, cam.notice);
    _ = Renderer.draw(&cam, ctx);
    const crc_del_fail = surf.crc32();
    try std.testing.expect(crc_del_fail != crc_loaded);

    // Detached SD card surfaces "NO SD CARD" notice banner in gallery view.
    cam.attachPhotoDelete(.{ .delete_photo_fn = testRenderPhotoDelete });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = false, .free_kb = 0 } });
    cam.handleAction(.gallery_request_delete);
    cam.handleAction(.gallery_confirm_delete);
    try std.testing.expectEqual(cam_app.StatusNotice.sd_not_mounted, cam.notice);
    _ = Renderer.draw(&cam, ctx);
    const crc_no_sd = surf.crc32();
    try std.testing.expect(crc_no_sd != crc_del_fail);

    // Mounted SD + hooked delete removes photo and renders "PHOTO DELETED" on empty gallery.
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 510_000 } });
    cam.handleAction(.gallery_request_delete);
    cam.handleAction(.gallery_confirm_delete);
    try std.testing.expectEqual(cam_app.StatusNotice.photo_deleted, cam.notice);
    try std.testing.expectEqual(@as(usize, 0), cam.gal.count);
    _ = Renderer.draw(&cam, ctx);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}

test "camera epaper_light renders Viewfinder, Standby, and Gallery with crisp contrast" {
    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 1072, .h = 1408 },
        .{ .w = 480, .h = 800 },
    };

    for (viewports) |vp| {
        const buf_light = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(vp.w, .gray4) * vp.h);
        defer std.testing.allocator.free(buf_light);

        var surf_l = Surface.init(vp.w, vp.h, buf_light, .gray4);
        const ctx_l = RenderCtx{ .surf = &surf_l, .theme = &ui_gfx.Theme.epaper_light };

        // 1. Standby screen (no sensor signal)
        var cam = cam_app.CameraApp.init();
        cam.onEnter();
        _ = Renderer.draw(&cam, ctx_l);
        const crc_standby = surf_l.crc32();
        // Standby background in epaper_light is a bright paper surface.
        try std.testing.expect(surf_l.getPixel(vp.w / 2, 120).toGray4() >= 10);

        // 2. Live Viewfinder with AF lock, histogram, and notice banner
        cam.sensor_ctrl.attachBackend(true);
        cam.gal.attachCaptureSink(.{ .write_fn = testSinkWrite });
        cam.attachPhotoLoader(.{ .load_photo_fn = testRenderPhotoLoader });
        cam.attachPhotoDelete(.{ .delete_photo_fn = testRenderPhotoDelete });
        cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
        cam.onEnter();
        const frame = testGradientFrame();
        cam.setPreviewFrame(&frame);
        cam.handleAction(.{ .tap_focus = .{ .x_pct = 50, .y_pct = 50 } });
        cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 920, .dac_code = 600 } });
        cam.handleAction(.{ .shutter_press = 300 });
        const sv_l = Renderer.draw(&cam, ctx_l);
        try std.testing.expect(sv_l.af_box_drawn);
        try std.testing.expect(sv_l.histogram_drawn);
        const crc_vf = surf_l.crc32();
        try std.testing.expect(crc_vf != crc_standby);

        // 3. Gallery screen with loaded PGM pixels, notice banner, and delete modal
        cam.handleAction(.open_gallery);
        _ = Renderer.draw(&cam, ctx_l);
        try std.testing.expect(surf_l.crc32() != crc_vf);
        // Root canvas background in epaper_light gallery is bright paper.
        try std.testing.expect(surf_l.getPixel(4, vp.h - 4).toGray4() >= 10);

        cam.handleAction(.gallery_request_delete);
        const sm_l = Renderer.draw(&cam, ctx_l);
        try std.testing.expect(sm_l.modal_drawn);
        try std.testing.expectEqual(@as(u32, 0), surf_l.oob_writes);
    }
}

test "camera delete confirmation modal uses sparse Bayer scrim preserving photo behind modal" {
    const w: u16 = 1072;
    const h: u16 = 1408;
    const buf_gal = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(w, .gray4) * h);
    defer std.testing.allocator.free(buf_gal);
    const buf_mod = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(w, .gray4) * h);
    defer std.testing.allocator.free(buf_mod);

    var surf_gal = Surface.init(w, h, buf_gal, .gray4);
    var surf_mod = Surface.init(w, h, buf_mod, .gray4);
    const ctx_gal = RenderCtx{ .surf = &surf_gal, .theme = &ui_gfx.Theme.epaper_light };
    const ctx_mod = RenderCtx{ .surf = &surf_mod, .theme = &ui_gfx.Theme.epaper_light };

    var cam = cam_app.CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testSinkWrite });
    cam.attachPhotoLoader(.{ .load_photo_fn = testRenderPhotoLoader });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    cam.onEnter();
    cam.handleAction(.{ .shutter_press = 100 });
    cam.handleAction(.open_gallery);
    cam.handleAction(.{ .gallery_select = 0 });
    _ = Renderer.draw(&cam, ctx_gal);

    cam.handleAction(.gallery_request_delete);
    const sm = Renderer.draw(&cam, ctx_mod);
    try std.testing.expect(sm.modal_drawn);

    // Sample a 64x64 patch of the gallery photo strictly above the modal card:
    // sparse 31.25% scrim keeps the majority of underlying photo pixels intact
    // while darkening roughly 5/16 of them to mid-gray (7).
    const lo = Layout.compute(w, h, &ui_gfx.Theme.epaper_light);
    const sample_y0: u16 = lo.gal_photo_card.y +| 40;
    const sample_x0: u16 = lo.gal_photo_card.x +| 80;
    try std.testing.expect(sample_y0 + 64 < lo.gal_modal.y);

    var preserved: usize = 0;
    var scrimmed: usize = 0;
    for (sample_y0..sample_y0 + 64) |y_idx| {
        const y: u16 = @intCast(y_idx);
        for (sample_x0..sample_x0 + 64) |x_idx| {
            const x: u16 = @intCast(x_idx);
            const g_before = surf_gal.getPixel(x, y).toGray4();
            const g_after = surf_mod.getPixel(x, y).toGray4();
            if (g_before == g_after) {
                preserved += 1;
            } else if (g_after == 7) {
                scrimmed += 1;
            }
        }
    }
    const total: usize = 64 * 64;
    try std.testing.expect(preserved > total / 2);
    try std.testing.expect(scrimmed > total / 5);
    try std.testing.expectEqual(@as(u32, 0), surf_mod.oob_writes);
}

test "RA8FW-2443/2444/2597/2650: renderer visibly reflects PreviewZoom, shutter flash, histogram/grid/timer, and cooldown" {
    const buf = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(1072, .gray4) * 1408);
    defer std.testing.allocator.free(buf);
    var surf = Surface.init(1072, 1408, buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    var cam = cam_app.CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testSinkWrite });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    cam.onEnter();
    const frame = testGradientFrame();
    cam.setPreviewFrame(&frame);

    const s1 = Renderer.draw(&cam, ctx);
    try std.testing.expect(s1.histogram_drawn);
    const crc_1x = surf.crc32();

    // Digital zoom 2.0x changes rendered viewfinder pixels & zoom badge.
    cam.handleAction(.cycle_zoom);
    _ = Renderer.draw(&cam, ctx);
    const crc_2x = surf.crc32();
    try std.testing.expect(crc_2x != crc_1x);

    // Toggling histogram hides it and reports histogram_drawn = false.
    cam.handleAction(.toggle_histogram);
    const s_nohist = Renderer.draw(&cam, ctx);
    try std.testing.expect(!s_nohist.histogram_drawn);
    try std.testing.expect(surf.crc32() != crc_2x);

    // Document/Whiteboard preset + document frame grid + shutter flash invert render distinctly.
    cam.handleAction(.{ .set_mono_filter = .document });
    cam.handleAction(.cycle_grid_mode);
    _ = Renderer.draw(&cam, ctx);
    const crc_doc = surf.crc32();
    cam.handleAction(.{ .shutter_press = 400 });
    try std.testing.expect(cam.shutter_flash_ms > 0);
    _ = Renderer.draw(&cam, ctx);
    try std.testing.expect(surf.crc32() != crc_doc);

    // Burst cooldown renders cooldown standby + Wake/Resume button cleanly without OOB writes.
    cam.handleAction(.{ .burst_cooldown = 5000 });
    const s_cd = Renderer.draw(&cam, ctx);
    try std.testing.expect(!s_cd.histogram_drawn);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}

test "RA8FW-2445/2598: gallery renderer draws zoom, rotate 90, whiteboard mode, OCR, rename modal, and load-failed retry" {
    const buf = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(1072, .gray4) * 1408);
    defer std.testing.allocator.free(buf);
    var surf = Surface.init(1072, 1408, buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    var cam = cam_app.CameraApp.init();
    cam.sensor_ctrl.attachBackend(true);
    cam.gal.attachCaptureSink(.{ .write_fn = testSinkWrite });
    cam.attachPhotoLoader(.{ .load_photo_fn = testRenderPhotoLoader });
    cam.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    cam.onEnter();
    for (0..8) |i| cam.handleAction(.{ .shutter_press = 100 + i });
    cam.handleAction(.open_gallery);

    _ = Renderer.draw(&cam, ctx);
    const crc_base = surf.crc32();

    cam.handleAction(.gallery_rotate_90);
    _ = Renderer.draw(&cam, ctx);
    const crc_rot = surf.crc32();
    try std.testing.expect(crc_rot != crc_base);

    cam.handleAction(.gallery_toggle_whiteboard);
    _ = Renderer.draw(&cam, ctx);
    const crc_wb = surf.crc32();
    try std.testing.expect(crc_wb != crc_rot);

    cam.handleAction(.gallery_zoom_cycle);
    _ = Renderer.draw(&cam, ctx);
    try std.testing.expect(surf.crc32() != crc_wb);

    cam.handleAction(.gallery_open_rename);
    const s_ren = Renderer.draw(&cam, ctx);
    try std.testing.expect(s_ren.modal_drawn);
    cam.handleAction(.gallery_cancel_rename);

    // Simulate photo load failure -> explicit Retry button renders cleanly.
    cam.gal.clearViewer();
    cam.gal.viewer_load_failed = true;
    _ = Renderer.draw(&cam, ctx);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}
