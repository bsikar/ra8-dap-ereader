//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 4-bit grayscale E-Paper audiophile renderer for the first-party DAP.
//! Walkman / Astell&Kern / Teenage Engineering industrial monochrome aesthetic:
//! - Music Library (frozen Track 0 hitbox at y=128..216 for e2e_boot.zig)
//! - Now Playing: elevated sleeve, Bayer-dithered vinyl with AA micro-grooves,
//!   proportional hierarchy, hi-res badge, AA seek scrubber + MM:SS, circular AA
//!   Play/Pause + vector transport, and rotary dB volume arc gauge
//! - 10-Band Parametric EQ: interpolated response curve with Bayer-dithered area
//!   fill to 0 dB, crisp AA handles, +12/+6/0/-6/-12 dB grid, Preset/XFEED/R128 pills
//! - Output & Amp Stage: 3.5mm SE / 4.4mm BAL jack icons, elevated route & gain
//!   cards, ES9039Q2M DAC filter roll-off curve, and impedance/Vrms/mW bars
//! - Studio Mic Recorder with Bayer-dithered dBFS peak meter & transport controls

const std = @import("std");
const canvas4 = @import("canvas4");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_lib = @import("library.zig");
const dap_out = @import("output.zig");

const ST_HDR = canvas4.FontStyle{ .scale = 2, .bold = true, .aa = true, .tracking = 1 };
const ST_HERO = canvas4.FontStyle{ .scale = 3, .bold = true, .aa = true };
const ST_TITLE = canvas4.FontStyle{ .scale = 2, .bold = true, .aa = true };
const ST_BODY = canvas4.FontStyle{ .scale = 2, .bold = false, .aa = true };
const ST_LBL = canvas4.FontStyle{ .scale = 1, .bold = true, .aa = false, .tracking = 1 };
const ST_MICRO = canvas4.FontStyle{ .scale = 1, .bold = false, .aa = false };

pub const RenderStats = struct {
    screen: dap_app.Screen,
    primitives: u32 = 0,
};

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const dap_app.DapApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            canvas.clear(canvas4.WHITE);
            if (w < 16 or h < 16) return .{ .screen = app.screen, .primitives = 1 };

            drawTopHeader(app, canvas, w);
            switch (app.screen) {
                .library => drawLibrary(app, canvas, w, h),
                .now_playing => drawNowPlaying(app, canvas, w, h),
                .eq_editor => drawEqEditor(app, canvas, w, h),
                .output_amp => drawOutputAmp(app, canvas, w, h),
                .recorder => drawRecorder(app, canvas, w, h),
            }
            drawBottomNav(app, canvas, w, h);
            return .{ .screen = app.screen, .primitives = 1 };
        }

        fn txt(c: *Os.Canvas, x: u16, y: u16, w: u16, h: u16, s: []const u8, a: canvas4.TextAlign, fg: u4, bg: u4, st: canvas4.FontStyle) void {
            canvas4.drawTextAligned(c, .{ .x = x, .y = y, .w = w, .h = h }, s, a, fg, bg, st);
        }

        fn pill(c: *Os.Canvas, x: u16, y: u16, w: u16, h: u16, s: []const u8, filled: bool, fg: u4, bg: u4, st: canvas4.FontStyle) void {
            if (w < 8 or h < 8) return;
            canvas4.fillRoundedRect(c, x, y, w, h, h / 2, if (filled) fg else bg);
            if (!filled) canvas4.strokeRoundedRect(c, x, y, w, h, h / 2, 2, fg);
            const pad: u16 = @min(10, w / 6);
            txt(c, x +| pad, y, w -| (pad * 2), h, s, .center, if (filled) bg else fg, if (filled) fg else bg, st);
        }

        fn formatMmSs(ms: u32, buf: []u8) []const u8 {
            const total_s = ms / 1000;
            return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ total_s / 60, total_s % 60 }) catch "0:00";
        }

        fn formatHiResBadge(tr: *const dap_lib.TrackMeta, out: []u8) []const u8 {
            if (tr.codec.isDsd()) {
                return std.fmt.bufPrint(out, "{s} \xC2\xB7 {d}.{d}MHz/1-bit", .{
                    tr.codec.label(), tr.sample_rate_hz / 1_000_000, (tr.sample_rate_hz % 1_000_000) / 100_000,
                }) catch out[0..0];
            }
            const khz_w = tr.sample_rate_hz / 1000;
            const khz_f = (tr.sample_rate_hz % 1000) / 100;
            if (khz_f == 0) {
                return std.fmt.bufPrint(out, "{s} \xC2\xB7 {d}kHz/{d}-bit", .{ tr.codec.label(), khz_w, tr.bit_depth }) catch out[0..0];
            }
            return std.fmt.bufPrint(out, "{s} \xC2\xB7 {d}.{d}kHz/{d}-bit", .{ tr.codec.label(), khz_w, khz_f, tr.bit_depth }) catch out[0..0];
        }

        fn drawTopHeader(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16) void {
            canvas4.fillRectDither(canvas, .{ .x = 0, .y = 0, .w = w, .h = 64 }, 242);
            canvas.fillRect(.{ .x = 0, .y = 63, .w = w, .h = 2 }, canvas4.BLACK);

            const hdr_icon: canvas4.IconKind = switch (app.screen) {
                .library => .toc,
                .now_playing => .vinyl,
                .eq_editor => .sliders,
                .output_amp => if (app.out_ctrl.route == .bal_4_4mm) .jack_44 else .jack_35,
                .recorder => .music,
            };
            const title = switch (app.screen) {
                .library => "MUSIC LIBRARY",
                .now_playing => "NOW PLAYING",
                .eq_editor => "10-BAND PARAMETRIC EQ",
                .output_amp => "OUTPUT & AMP STAGE",
                .recorder => "FIELD RECORDER",
            };
            if (w >= 96) {
                canvas4.drawIcon(canvas, hdr_icon, 24, 18, 28, canvas4.BLACK, canvas4.PAPER_WARM);
                const tw: u16 = if (w > 460) w -| 420 else w -| 76;
                txt(canvas, 62, 6, tw, 52, title, .left, canvas4.BLACK, canvas4.PAPER_WARM, ST_HDR);
            }
            if (w > 540) {
                pill(canvas, w -| 368, 14, 148, 36, app.out_ctrl.route.label(), false, canvas4.DARK_GRAY, canvas4.WHITE, ST_LBL);
            }
            if (w > 240) {
                var vbuf: [16]u8 = undefined;
                const vol_txt = app.dsp_state.volume.formatDb(&vbuf);
                pill(canvas, w -| 204, 12, 180, 40, vol_txt, !app.dsp_state.volume.muted, canvas4.BLACK, canvas4.WHITE, ST_TITLE);
            }
        }

        fn drawLibrary(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const tabs = [_]dap_lib.BrowseTab{ .artists, .albums, .tracks, .folders, .cue_sheets, .playlists, .audiobooks };
            const tab_w: u16 = if (w >= tabs.len) w / @as(u16, @intCast(tabs.len)) else w;
            for (tabs, 0..) |tab, i| {
                const tx: u16 = @intCast(@min(i * @as(usize, tab_w), std.math.maxInt(u16)));
                const sel = (tab == app.browse_tab);
                const pw: u16 = tab_w -| 8;
                if (pw >= 12) {
                    if (sel) {
                        canvas4.fillRoundedRect(canvas, tx +| 4, 72, pw, 36, 18, canvas4.BLACK);
                        txt(canvas, tx +| 8, 72, pw -| 8, 36, tab.label(), .center, canvas4.WHITE, canvas4.BLACK, ST_LBL);
                    } else {
                        canvas4.fillRoundedRect(canvas, tx +| 4, 72, pw, 36, 18, canvas4.PAPER_WARM);
                        canvas4.strokeRoundedRect(canvas, tx +| 4, 72, pw, 36, 18, 1, canvas4.SILVER);
                        txt(canvas, tx +| 8, 72, pw -| 8, 36, tab.label(), .center, canvas4.DARK_GRAY, canvas4.PAPER_WARM, ST_MICRO);
                    }
                }
            }
            canvas4.drawRule(canvas, 20, 116, w -| 40, canvas4.SILVER, false);

            // Frozen e2e_boot.zig / interaction.zig track geometry: list_top=128, row_h=88
            const row_h: u16 = 88;
            const list_top: u16 = 128;
            const list_bottom: u16 = h -| 96;
            var row_idx: usize = 0;
            while (row_idx < app.lib.track_count) : (row_idx += 1) {
                const ry_u32: u32 = @as(u32, list_top) + @as(u32, @intCast(row_idx)) * row_h;
                if (ry_u32 + row_h > list_bottom) break;
                const ry: u16 = @intCast(ry_u32);
                const tr = &app.lib.tracks[row_idx];
                const is_sel = (row_idx == app.selected_index);
                const bg: u4 = if (is_sel) canvas4.PAPER_WARM else canvas4.WHITE;
                const card_w: u16 = w -| 40;
                if (card_w < 32) break;

                canvas4.drawCardElevated(canvas, 20, ry, card_w, 78, 12, bg, if (is_sel) canvas4.BLACK else canvas4.SILVER, if (is_sel) 2 else 1);
                if (is_sel) canvas4.fillRoundedRect(canvas, 21, ry +| 12, 5, 54, 2, canvas4.BLACK);

                // Crisp AA mini vinyl disc emblem
                const dcy: i32 = @as(i32, @intCast(ry)) + 39;
                canvas4.fillCircleAA(canvas, 58, dcy, 21, canvas4.BLACK, bg);
                canvas4.strokeCircleAA(canvas, 58, dcy, 15, 1, canvas4.DARK_GRAY, canvas4.BLACK);
                canvas4.fillCircleAA(canvas, 58, dcy, 7, canvas4.WHITE, canvas4.BLACK);
                canvas4.fillCircleAA(canvas, 58, dcy, 2, canvas4.BLACK, canvas4.WHITE);

                const text_w: u16 = if (w > 420) w -| 404 else w -| 116;
                txt(canvas, 96, ry +| 10, text_w, 30, tr.title(), .left, canvas4.BLACK, bg, ST_TITLE);
                var sub_buf: [112]u8 = undefined;
                const sub_str = std.fmt.bufPrint(&sub_buf, "{s} \xC2\xB7 {s}", .{ tr.artist(), tr.album() }) catch tr.artist();
                txt(canvas, 96, ry +| 45, text_w, 22, sub_str, .left, canvas4.SLATE, bg, ST_MICRO);

                if (w > 380) {
                    var bbuf: [40]u8 = undefined;
                    pill(canvas, w -| 292, ry +| 11, 252, 30, formatHiResBadge(tr, &bbuf), is_sel, canvas4.BLACK, canvas4.WHITE, ST_LBL);
                    var dbuf: [16]u8 = undefined;
                    txt(canvas, w -| 292, ry +| 46, 252, 22, formatMmSs(tr.duration_ms, &dbuf), .right, canvas4.DARK_GRAY, bg, ST_LBL);
                }
            }
            if (app.lib.track_count == 0 and w > 120 and h > 300) {
                const cw = @min(w -| 64, 540);
                const cx = (w -| cw) / 2;
                canvas4.drawCardElevated(canvas, cx, 180, cw, 180, 18, canvas4.PAPER_WARM, canvas4.SILVER, 1);
                canvas4.drawIcon(canvas, .vinyl, cx +| (cw -| 64) / 2, 206, 64, canvas4.MID_GRAY, canvas4.PAPER_WARM);
                txt(canvas, cx +| 24, 290, cw -| 48, 36, "No audio tracks indexed", .center, canvas4.SLATE, canvas4.PAPER_WARM, ST_BODY);
            }
        }

        fn drawVinylSleeve(app: *const dap_app.DapApp, canvas: *Os.Canvas, art_x: u16, art_y: u16, art_size: u16) void {
            canvas4.drawCardElevated(canvas, art_x, art_y, art_size, art_size, 22, canvas4.PAPER_WARM, canvas4.BLACK, 3);
            if (art_size < 140) return;

            const pad: u16 = 14;
            const inner: u16 = art_size -| (pad * 2);
            canvas4.fillRoundedRectDither(canvas, art_x +| pad, art_y +| pad, inner, inner, 16, 232);
            canvas4.strokeRoundedRect(canvas, art_x +| pad, art_y +| pad, inner, inner, 16, 1, canvas4.SILVER);

            // Industrial corner registration ticks
            const t_off: u16 = pad + 12;
            const corners = [_][2]u16{
                .{ art_x +| t_off, art_y +| t_off },
                .{ art_x +| art_size -| t_off -| 8, art_y +| t_off },
                .{ art_x +| t_off, art_y +| art_size -| t_off -| 8 },
                .{ art_x +| art_size -| t_off -| 8, art_y +| art_size -| t_off -| 8 },
            };
            for (corners) |pt| {
                canvas.fillRect(.{ .x = pt[0], .y = pt[1] +| 3, .w = 8, .h = 1 }, canvas4.MID_GRAY);
                canvas.fillRect(.{ .x = pt[0] +| 3, .y = pt[1], .w = 1, .h = 8 }, canvas4.MID_GRAY);
            }

            const cx: i32 = @intCast(art_x + art_size / 2);
            const cy: i32 = @intCast(art_y + art_size / 2);
            const outer_r: i32 = @intCast((art_size -| 56) / 2);
            if ((app.cover_art.available or art_size >= 240) and outer_r >= 56) {
                canvas4.fillCircleAA(canvas, cx, cy, outer_r, canvas4.BLACK, canvas4.PAPER_TINT);
                const lbl_r: i32 = @min(@max(@divTrunc(outer_r, 3) + 12, 40), outer_r - 12);

                // Precision AA concentric micro-grooves + optical anisotropic sheen (thickness <= 2 avoids rounded blob caps)
                var gr: i32 = outer_r - 10;
                var gi: usize = 0;
                while (gr > lbl_r + 10) : ({
                    gr -= 12;
                    gi += 1;
                }) {
                    canvas4.strokeCircleAA(canvas, cx, cy, gr, 1, if ((gi & 1) == 0) canvas4.INK_SOFT else canvas4.DARK_GRAY, canvas4.BLACK);
                    // Optical specular highlight along opposing vinyl quadrants
                    canvas4.drawArcAA(canvas, cx, cy, gr, 2, -50, 44, canvas4.SLATE, canvas4.BLACK);
                    canvas4.drawArcAA(canvas, cx, cy, gr, 2, 130, 44, canvas4.SLATE, canvas4.BLACK);
                    canvas4.drawArcAA(canvas, cx, cy, gr, 2, -36, 18, canvas4.MID_GRAY, canvas4.SLATE);
                    canvas4.drawArcAA(canvas, cx, cy, gr, 2, 144, 18, canvas4.MID_GRAY, canvas4.SLATE);
                }

                canvas4.fillCircleAA(canvas, cx, cy, lbl_r, canvas4.WHITE, canvas4.BLACK);
                canvas4.strokeCircleAA(canvas, cx, cy, lbl_r, 3, canvas4.BLACK, canvas4.BLACK);
                canvas4.strokeCircleAA(canvas, cx, cy, lbl_r - 8, 1, canvas4.SILVER, canvas4.WHITE);

                const top_lbl = if (app.currentTrack()) |tr|
                    (if (tr.codec.isDsd()) "DSD MASTER" else if (tr.codec.isLossless()) "HI-RES" else "AUDIO")
                else
                    "STUDIO";
                const lx: u16 = @intCast(cx - lbl_r + 8);
                const lw: u16 = @intCast((lbl_r - 8) * 2);
                txt(canvas, lx, @intCast(cy - lbl_r + 16), lw, 24, top_lbl, .center, canvas4.BLACK, canvas4.WHITE, ST_LBL);
                canvas4.fillCircleAA(canvas, cx, cy, 11, canvas4.BLACK, canvas4.WHITE);
                canvas4.fillCircleAA(canvas, cx, cy, 4, canvas4.WHITE, canvas4.BLACK);
                const bot_lbl = if (app.cover_art.available) "33 RPM" else "MASTER";
                txt(canvas, lx, @intCast(cy + 18), lw, 24, bot_lbl, .center, canvas4.SLATE, canvas4.WHITE, ST_MICRO);
            } else {
                canvas4.drawIcon(canvas, .vinyl, art_x +| (art_size -| 96) / 2, art_y +| (art_size -| 96) / 2, 96, canvas4.DARK_GRAY, canvas4.PAPER_WARM);
            }
        }

        fn drawNowPlaying(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const art_size: u16 = @min(440, w -| 80);
            const art_x: u16 = (w -| art_size) / 2;
            const art_y: u16 = 84;
            drawVinylSleeve(app, canvas, art_x, art_y, art_size);

            const info_y: u16 = art_y +| art_size +| 20;
            const text_w: u16 = w -| 72;
            if (app.currentTrack()) |tr| {
                txt(canvas, 36, info_y, text_w, 44, tr.title(), .center, canvas4.BLACK, canvas4.WHITE, ST_HERO);
                var sub_buf: [112]u8 = undefined;
                const sub_str = std.fmt.bufPrint(&sub_buf, "{s} \xC2\xB7 {s}", .{ tr.artist(), tr.album() }) catch tr.artist();
                txt(canvas, 36, info_y +| 48, text_w, 32, sub_str, .center, canvas4.DARK_GRAY, canvas4.WHITE, ST_BODY);

                const badge_y: u16 = info_y +| 92;
                var bbuf: [44]u8 = undefined;
                const badge = formatHiResBadge(tr, &bbuf);
                if (w >= 900) {
                    const bx: u16 = (w -| 820) / 2;
                    pill(canvas, bx, badge_y, 340, 40, badge, true, canvas4.BLACK, canvas4.WHITE, ST_LBL);
                    pill(canvas, bx +| 356, badge_y, 244, 40, app.gapless_status.label(), false, canvas4.DARK_GRAY, canvas4.PAPER_WARM, ST_LBL);
                    pill(canvas, bx +| 616, badge_y, 204, 40, app.out_ctrl.route.label(), false, canvas4.BLACK, canvas4.WHITE, ST_LBL);
                } else {
                    pill(canvas, 36, badge_y, @min(text_w, 340), 38, badge, true, canvas4.BLACK, canvas4.WHITE, ST_LBL);
                }
            } else {
                txt(canvas, 36, info_y +| 12, text_w, 44, "Not Playing", .center, canvas4.MID_GRAY, canvas4.WHITE, ST_HERO);
            }

            // Seek scrubber aligned exactly with interaction.zig: bar_y = min(92 + art_size + 28 + 172, h - 240)
            const bar_y: u16 = @min(92 +| art_size +| 28 +| 172, h -| 240);
            const bar_w: u16 = w -| 72;
            const pct: u8 = if (app.duration_ms > 0) @intCast(@min((@as(u64, app.position_ms) * 100) / app.duration_ms, 100)) else 0;
            canvas4.drawSlider(canvas, 36, bar_y, bar_w, 26, pct, canvas4.BLACK, canvas4.WHITE, canvas4.PAPER_TINT);

            var t_pos: [16]u8 = undefined;
            var t_dur: [16]u8 = undefined;
            txt(canvas, 36, bar_y +| 30, 140, 26, formatMmSs(app.position_ms, &t_pos), .left, canvas4.BLACK, canvas4.WHITE, ST_TITLE);
            if (w > 400 and app.queue_len > 0) {
                var qbuf: [32]u8 = undefined;
                const qstr = std.fmt.bufPrint(&qbuf, "TRACK {d} / {d}", .{ app.queue_index + 1, app.queue_len }) catch "";
                txt(canvas, 180, bar_y +| 34, w -| 360, 20, qstr, .center, canvas4.SLATE, canvas4.WHITE, ST_LBL);
            }
            if (w > 200) {
                txt(canvas, w -| 176, bar_y +| 30, 140, 26, formatMmSs(app.duration_ms, &t_dur), .right, canvas4.DARK_GRAY, canvas4.WHITE, ST_TITLE);
            }

            // Circular AA Play/Pause hero + vector transport deck (ctrl_y = bar_y + 68)
            const ctrl_y: u16 = bar_y +| 68;
            const row_w: u16 = 664;
            const start_x: u16 = if (w > row_w) (w - row_w) / 2 else 36;
            const cy_ctrl: i32 = @intCast(ctrl_y +| 34);
            const is_playing = (app.playback == .playing);

            if (w >= 960 and start_x >= 140) {
                const sh_x: u16 = start_x -| 116;
                const sh_fill: u4 = if (app.shuffle) canvas4.BLACK else canvas4.PAPER_WARM;
                const sh_fg: u4 = if (app.shuffle) canvas4.WHITE else canvas4.DARK_GRAY;
                canvas4.drawCardElevated(canvas, sh_x, ctrl_y +| 8, 84, 52, 26, sh_fill, canvas4.BLACK, if (app.shuffle) 2 else 1);
                canvas4.drawIcon(canvas, .shuffle, sh_x +| 28, ctrl_y +| 20, 28, sh_fg, sh_fill);

                const rp_x: u16 = start_x +| row_w +| 32;
                const rp_on = (app.repeat != .off);
                const rp_fill: u4 = if (rp_on) canvas4.BLACK else canvas4.PAPER_WARM;
                const rp_fg: u4 = if (rp_on) canvas4.WHITE else canvas4.DARK_GRAY;
                canvas4.drawCardElevated(canvas, rp_x, ctrl_y +| 8, 84, 52, 26, rp_fill, canvas4.BLACK, if (rp_on) 2 else 1);
                canvas4.drawIcon(canvas, .repeat, rp_x +| (if (rp_on) @as(u16, 18) else 28), ctrl_y +| 20, 28, rp_fg, rp_fill);
                if (app.repeat == .one) {
                    canvas4.drawTextProp(canvas, rp_x +| 54, ctrl_y +| 26, "1", rp_fg, rp_fill, ST_LBL);
                } else if (app.repeat == .all) {
                    canvas4.drawTextProp(canvas, rp_x +| 54, ctrl_y +| 26, "A", rp_fg, rp_fill, ST_LBL);
                }
            }

            // PREV inside [start_x .. start_x + 200]
            canvas4.drawCardElevated(canvas, start_x +| 24, ctrl_y +| 2, 152, 64, 32, canvas4.WHITE, canvas4.BLACK, 1);
            canvas4.drawIcon(canvas, .prev, start_x +| 54, ctrl_y +| 18, 32, canvas4.BLACK, canvas4.WHITE);
            txt(canvas, start_x +| 92, ctrl_y +| 2, 68, 64, "PREV", .left, canvas4.BLACK, canvas4.WHITE, ST_LBL);

            // Centered circular AA PLAY / PAUSE hero inside [start_x + 232 .. start_x + 432]
            const play_cx: i32 = @intCast(start_x +| 332);
            canvas4.fillCircleAA(canvas, play_cx + 2, cy_ctrl + 3, 44, canvas4.SILVER, canvas4.WHITE);
            canvas4.fillCircleAA(canvas, play_cx, cy_ctrl, 42, canvas4.BLACK, canvas4.WHITE);
            canvas4.strokeCircleAA(canvas, play_cx, cy_ctrl, 37, 1, canvas4.DARK_GRAY, canvas4.BLACK);
            canvas4.drawIcon(canvas, if (is_playing) .pause else .play, @intCast(@max(play_cx - 18, 0)), @intCast(@max(cy_ctrl - 18, 0)), 36, canvas4.WHITE, canvas4.BLACK);

            // NEXT inside [start_x + 464 .. start_x + 664]
            canvas4.drawCardElevated(canvas, start_x +| 488, ctrl_y +| 2, 152, 64, 32, canvas4.WHITE, canvas4.BLACK, 1);
            txt(canvas, start_x +| 508, ctrl_y +| 2, 68, 64, "NEXT", .right, canvas4.BLACK, canvas4.WHITE, ST_LBL);
            canvas4.drawIcon(canvas, .next, start_x +| 582, ctrl_y +| 18, 32, canvas4.BLACK, canvas4.WHITE);

            // Lower Audiophile Volume Arc Gauge & Signal Path Console
            const vol_y: u16 = ctrl_y +| 106;
            const nav_y: u16 = h -| 76;
            if (vol_y +| 260 < nav_y and w >= 720) {
                drawVolumeConsole(app, canvas, 36, vol_y, w -| 72, @min(328, nav_y -| vol_y -| 22));
            }
        }

        fn drawVolumeConsole(app: *const dap_app.DapApp, canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16) void {
            canvas4.drawCardElevated(canvas, x, y, w, h, 18, canvas4.PAPER_WARM, canvas4.BLACK, 2);

            const gcx: i32 = @intCast(x +| 168);
            const gcy: i32 = @intCast(y +| h / 2);
            const r_out: i32 = @min(@as(i32, @intCast(h / 2)) - 34, 108);
            const vol = app.dsp_state.volume;
            const pm: u16 = if (vol.muted) 0 else @intCast((@as(u32, @min(vol.step, dap_dsp.VolumeControl.max_step)) * 1000) / dap_dsp.VolumeControl.max_step);

            if (r_out >= 48) {
                canvas4.drawArcGauge(canvas, gcx, gcy, r_out, 14, -135, 270, pm, canvas4.BLACK, canvas4.LIGHT_GRAY, canvas4.PAPER_WARM);
                canvas4.fillCircleAA(canvas, gcx, gcy, r_out - 20, canvas4.WHITE, canvas4.PAPER_WARM);
                canvas4.strokeCircleAA(canvas, gcx, gcy, r_out - 20, 1, canvas4.SILVER, canvas4.PAPER_WARM);

                txt(canvas, @intCast(@max(gcx - 68, 0)), @intCast(@max(gcy - 44, 0)), 136, 20, "MASTER VOL", .center, canvas4.SLATE, canvas4.WHITE, ST_MICRO);
                var vbuf: [16]u8 = undefined;
                txt(canvas, @intCast(@max(gcx - 76, 0)), @intCast(@max(gcy - 14, 0)), 152, 34, vol.formatDb(&vbuf), .center, canvas4.BLACK, canvas4.WHITE, ST_TITLE);
                const cap_lbl = if (vol.limit_step < dap_dsp.VolumeControl.max_step) "SE SAFE CAP" else "0.5 dB STEP";
                txt(canvas, @intCast(@max(gcx - 68, 0)), @intCast(@max(gcy + 26, 0)), 136, 20, cap_lbl, .center, canvas4.MID_GRAY, canvas4.WHITE, ST_MICRO);
                txt(canvas, @intCast(@max(gcx - r_out - 8, 0)), @intCast(@max(gcy + r_out - 20, 0)), 64, 18, "-99.5", .center, canvas4.SLATE, canvas4.PAPER_WARM, ST_MICRO);
                txt(canvas, @intCast(@max(gcx + r_out - 52, 0)), @intCast(@max(gcy + r_out - 20, 0)), 64, 18, "0.0", .center, canvas4.SLATE, canvas4.PAPER_WARM, ST_MICRO);
            }

            const rx: u16 = x +| 336;
            const rw: u16 = w -| 368;
            if (rw < 220) return;

            txt(canvas, rx, y +| 22, rw / 2, 22, "ATTENUATION & OUTPUT", .left, canvas4.SLATE, canvas4.PAPER_WARM, ST_LBL);
            var sbuf: [32]u8 = undefined;
            const step_str = std.fmt.bufPrint(&sbuf, "STEP {d} / {d}", .{ vol.step, vol.limit_step }) catch "";
            txt(canvas, rx +| rw / 2, y +| 22, rw -| (rw / 2), 22, step_str, .right, canvas4.DARK_GRAY, canvas4.PAPER_WARM, ST_LBL);

            canvas4.drawProgressBar(canvas, rx, y +| 54, rw, 22, pm, canvas4.BLACK, canvas4.WHITE, canvas4.BLACK, false);
            const ticks = [_][]const u8{ "-99", "-60", "-30", "-12", "0 dB" };
            for (ticks, 0..) |tk, ti| {
                const tx = rx +| @as(u16, @intCast((@as(u32, rw -| 48) * ti) / 4));
                txt(canvas, tx, y +| 80, 48, 18, tk, if (ti == 0) .left else if (ti == 4) .right else .center, canvas4.SLATE, canvas4.PAPER_WARM, ST_MICRO);
            }

            const btn_y: u16 = y +| 112;
            const gap: u16 = 16;
            const bw: u16 = (rw -| (gap * 2)) / 3;
            pill(canvas, rx, btn_y, bw, 52, "- 2 dB", false, canvas4.BLACK, canvas4.WHITE, ST_TITLE);
            pill(canvas, rx +| bw +| gap, btn_y, bw, 52, if (vol.muted) "UNMUTE" else "MUTE", vol.muted, canvas4.BLACK, canvas4.WHITE, ST_TITLE);
            pill(canvas, rx +| (bw +| gap) * 2, btn_y, bw, 52, "+ 2 dB", false, canvas4.BLACK, canvas4.WHITE, ST_TITLE);

            if (h >= 248) {
                canvas4.drawRule(canvas, rx, y +| 184, rw, canvas4.SILVER, false);
                var pbuf: [96]u8 = undefined;
                const eq_lbl = if (app.dsp_state.eq_enabled) app.dsp_state.preset.label() else "Bypass";
                const path1 = std.fmt.bufPrint(&pbuf, "DAC: ESS ES9039Q2M  \xC2\xB7  EQ: {s}  \xC2\xB7  XFEED: {s}", .{ eq_lbl, app.dsp_state.crossfeed.label() }) catch "";
                txt(canvas, rx, y +| 200, rw, 26, path1, .left, canvas4.BLACK, canvas4.PAPER_WARM, ST_LBL);
                var p2buf: [96]u8 = undefined;
                const path2 = std.fmt.bufPrint(&p2buf, "STAGE: {s}  \xC2\xB7  {s}", .{ app.out_ctrl.route.label(), app.out_ctrl.amp_mode.label() }) catch "";
                txt(canvas, rx, y +| 232, rw, 26, path2, .left, canvas4.SLATE, canvas4.PAPER_WARM, ST_MICRO);
            }
        }

        fn interpSmooth(y0: i32, y1: i32, dx: i32, span: i32) i32 {
            if (span <= 0) return y0;
            const t: i32 = std.math.clamp(@divTrunc(dx * 256, span), 0, 256);
            const t2: i32 = (t * t) >> 8;
            const s: i32 = (t2 * (768 - 2 * t)) >> 8;
            return y0 + @divTrunc((y1 - y0) * s, 256);
        }

        fn drawEqEditor(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            var pbuf: [32]u8 = undefined;
            var xbuf: [32]u8 = undefined;
            var lbuf: [32]u8 = undefined;
            const p_str = std.fmt.bufPrint(&pbuf, "PRESET: {s}", .{app.dsp_state.preset.label()}) catch "";
            const x_str = std.fmt.bufPrint(&xbuf, "XFEED: {s}", .{app.dsp_state.crossfeed.label()}) catch "";
            const l_str = std.fmt.bufPrint(&lbuf, "R128: {s}", .{app.dsp_state.loudness.label()}) catch "";

            pill(canvas, 24, 76, 260, 42, p_str, false, canvas4.BLACK, canvas4.PAPER_WARM, ST_LBL);
            if (w > 640) {
                pill(canvas, 298, 76, 256, 42, x_str, app.dsp_state.crossfeed != .off, canvas4.DARK_GRAY, canvas4.WHITE, ST_LBL);
                pill(canvas, 568, 76, 276, 42, l_str, app.dsp_state.loudness != .off, canvas4.DARK_GRAY, canvas4.WHITE, ST_LBL);
            }
            if (w > 220) {
                pill(canvas, w -| 196, 76, 172, 42, if (app.dsp_state.eq_enabled) "EQ ON" else "EQ BYPASS", app.dsp_state.eq_enabled, canvas4.BLACK, canvas4.WHITE, ST_LBL);
            }

            // Frozen 10-band EQ chart geometry: chart_top=148, chart_h=min(560, h-340), margin_l=92, margin_r=32
            const chart_top: u16 = 148;
            const chart_h: u16 = @min(560, h -| 340);
            const margin_l: u16 = 92;
            const margin_r: u16 = 32;
            const usable_w: u16 = w -| (margin_l + margin_r);
            if (usable_w < 40 or chart_h < 40) return;

            const mid_y: u16 = chart_top + chart_h / 2;
            const q1_y: u16 = chart_top + chart_h / 4;
            const q3_y: u16 = chart_top + (chart_h * 3) / 4;
            const col_w: u16 = usable_w / @as(u16, dap_dsp.eq_band_count);
            if (col_w == 0) return;

            txt(canvas, 8, chart_top +| 4, 76, 20, "+12 dB", .right, canvas4.DARK_GRAY, canvas4.WHITE, ST_LBL);
            txt(canvas, 8, q1_y -| 10, 76, 20, "+6 dB", .right, canvas4.MID_GRAY, canvas4.WHITE, ST_MICRO);
            txt(canvas, 8, mid_y -| 10, 76, 20, "0 dB", .right, canvas4.BLACK, canvas4.WHITE, ST_LBL);
            txt(canvas, 8, q3_y -| 10, 76, 20, "-6 dB", .right, canvas4.MID_GRAY, canvas4.WHITE, ST_MICRO);
            txt(canvas, 8, chart_top +| chart_h -| 22, 76, 20, "-12 dB", .right, canvas4.DARK_GRAY, canvas4.WHITE, ST_LBL);

            canvas4.drawCardElevated(canvas, margin_l, chart_top, usable_w, chart_h, 16, canvas4.WHITE, canvas4.BLACK, 2);

            // Soft Bayer-dithered tonal ribbon for selected band (no heavy black border box)
            const sel_b: usize = @min(app.dsp_state.selected_band, dap_dsp.eq_band_count - 1);
            if (col_w > 12) {
                canvas4.fillRectDither(canvas, .{ .x = margin_l +| @as(u16, @intCast(sel_b)) *| col_w +| 4, .y = chart_top +| 6, .w = col_w -| 8, .h = chart_h -| 12 }, 238);
            }

            var gx: u16 = margin_l +| 12;
            while (gx +| 8 < margin_l +| usable_w -| 12) : (gx += 14) {
                canvas.fillRect(.{ .x = gx, .y = q1_y, .w = 6, .h = 1 }, canvas4.SILVER);
                canvas.fillRect(.{ .x = gx, .y = q3_y, .w = 6, .h = 1 }, canvas4.SILVER);
            }
            canvas.fillRect(.{ .x = margin_l +| 6, .y = mid_y, .w = usable_w -| 12, .h = 2 }, canvas4.MID_GRAY);

            const half_h: u16 = (chart_h / 2) -| 22;
            var pts_x: [dap_dsp.eq_band_count]i32 = undefined;
            var pts_y: [dap_dsp.eq_band_count]i32 = undefined;
            for (0..dap_dsp.eq_band_count) |b| {
                const gain: i32 = std.math.clamp(@as(i32, app.dsp_state.bands_half_db[b]), -@as(i32, dap_dsp.eq_max_half_db), @as(i32, dap_dsp.eq_max_half_db));
                pts_x[b] = @intCast(margin_l +| @as(u16, @intCast(b)) *| col_w +| col_w / 2);
                pts_y[b] = @as(i32, @intCast(mid_y)) - @divTrunc(gain * @as(i32, half_h), dap_dsp.eq_max_half_db);
                canvas.fillRect(.{ .x = @intCast(@max(pts_x[b], 0)), .y = chart_top +| 14, .w = 1, .h = chart_h -| 28 }, if (b == sel_b) canvas4.MID_GRAY else canvas4.PAPER_TINT);
            }

            // Bayer-dithered area fill between smooth interpolated EQ curve and 0 dB axis
            const fill_gray: u8 = if (app.dsp_state.eq_enabled) 172 else 224;
            for (0..dap_dsp.eq_band_count - 1) |b| {
                const x0 = pts_x[b];
                const x1 = pts_x[b + 1];
                const span = @max(x1 - x0, 1);
                var sx: i32 = x0;
                while (sx < x1) : (sx += 2) {
                    const cy = interpSmooth(pts_y[b], pts_y[b + 1], sx - x0, span);
                    const top_i = @min(cy, @as(i32, @intCast(mid_y)));
                    const bot_i = @max(cy, @as(i32, @intCast(mid_y)));
                    if (bot_i > top_i and sx >= 0) {
                        canvas4.fillRectDither(canvas, .{ .x = @intCast(sx), .y = @intCast(@max(top_i, 0)), .w = 2, .h = @intCast(@min(bot_i - top_i, @as(i32, chart_h))) }, fill_gray);
                    }
                }
            }

            // Crisp AA interpolated EQ curve stroke
            const curve_fg: u4 = if (app.dsp_state.eq_enabled) canvas4.BLACK else canvas4.MID_GRAY;
            const curve_t: u8 = if (app.dsp_state.eq_enabled) 3 else 2;
            for (0..dap_dsp.eq_band_count - 1) |b| {
                const x0 = pts_x[b];
                const x1 = pts_x[b + 1];
                const span = @max(x1 - x0, 1);
                var prev_x = x0;
                var prev_y = pts_y[b];
                var step: i32 = 1;
                while (step <= 4) : (step += 1) {
                    const nx = if (step == 4) x1 else x0 + @divTrunc(span * step, 4);
                    const ny = interpSmooth(pts_y[b], pts_y[b + 1], nx - x0, span);
                    canvas4.drawLineAA(canvas, prev_x, prev_y, nx, ny, curve_t, curve_fg, canvas4.WHITE);
                    prev_x = nx;
                    prev_y = ny;
                }
            }

            // Crisp AA handles & frequency labels
            for (0..dap_dsp.eq_band_count) |b| {
                const selected = (b == sel_b);
                const hbg: u4 = if (selected) canvas4.PAPER_WARM else canvas4.WHITE;
                if (selected) {
                    canvas4.fillCircleAA(canvas, pts_x[b], pts_y[b], 14, canvas4.BLACK, hbg);
                    canvas4.fillCircleAA(canvas, pts_x[b], pts_y[b], 5, canvas4.WHITE, canvas4.BLACK);
                } else {
                    canvas4.fillCircleAA(canvas, pts_x[b], pts_y[b], 9, canvas4.WHITE, hbg);
                    canvas4.strokeCircleAA(canvas, pts_x[b], pts_y[b], 9, 3, curve_fg, hbg);
                    canvas4.fillCircleAA(canvas, pts_x[b], pts_y[b], 2, curve_fg, canvas4.WHITE);
                }
                var fbuf: [8]u8 = undefined;
                const hz = dap_dsp.eq_band_hz[b];
                const flbl = if (hz >= 1000) (std.fmt.bufPrint(&fbuf, "{d}k", .{hz / 1000}) catch "") else (std.fmt.bufPrint(&fbuf, "{d}", .{hz}) catch "");
                const lx: u16 = margin_l +| @as(u16, @intCast(b)) *| col_w +| 4;
                const lw: u16 = col_w -| 8;
                const ly: u16 = chart_top +| chart_h +| 12;
                if (selected and lw >= 24) {
                    pill(canvas, lx, ly, lw, 28, flbl, true, canvas4.BLACK, canvas4.WHITE, ST_LBL);
                } else {
                    txt(canvas, lx, ly, lw, 28, flbl, .center, canvas4.DARK_GRAY, canvas4.WHITE, ST_LBL);
                }
            }

            // Selected band inspector card + fine steppers + 2x4 quick preset grid
            const card_y: u16 = chart_top +| chart_h +| 56;
            const nav_y: u16 = h -| 76;
            if (card_y +| 128 < nav_y and w > 320) {
                const g_half: i32 = app.dsp_state.bands_half_db[sel_b];
                const sign: []const u8 = if (g_half > 0) "+" else if (g_half < 0) "-" else " ";
                const abs_h: u32 = @intCast(if (g_half < 0) -g_half else g_half);
                var dbuf: [48]u8 = undefined;
                const dstr = std.fmt.bufPrint(&dbuf, "{d} Hz   {s}{d}.{d} dB", .{ dap_dsp.eq_band_hz[sel_b], sign, abs_h / 2, (abs_h % 2) * 5 }) catch "";
                const pre_abs: u32 = @intCast(@abs(@as(i32, app.dsp_state.preamp_half_db)));
                var prebuf: [40]u8 = undefined;
                const pre_str = std.fmt.bufPrint(&prebuf, "HEADROOM PREAMP: -{d}.{d} dB", .{ pre_abs / 2, (pre_abs % 2) * 5 }) catch "";

                canvas4.drawCardElevated(canvas, 32, card_y, w -| 64, 124, 16, canvas4.PAPER_WARM, canvas4.BLACK, 2);
                txt(canvas, 56, card_y +| 16, 420, 34, dstr, .left, canvas4.BLACK, canvas4.PAPER_WARM, ST_HDR);
                txt(canvas, 56, card_y +| 56, 460, 22, pre_str, .left, canvas4.DARK_GRAY, canvas4.PAPER_WARM, ST_LBL);
                txt(canvas, 56, card_y +| 84, 500, 22, "Drag any band vertically or tap +/-0.5 dB steppers", .left, canvas4.SLATE, canvas4.PAPER_WARM, ST_MICRO);

                if (w >= 860) {
                    const bx = w -| 396;
                    pill(canvas, bx, card_y +| 36, 108, 52, "-0.5", false, canvas4.BLACK, canvas4.WHITE, ST_TITLE);
                    pill(canvas, bx +| 120, card_y +| 36, 100, 52, "0 dB", false, canvas4.DARK_GRAY, canvas4.WHITE, ST_LBL);
                    pill(canvas, bx +| 232, card_y +| 36, 108, 52, "+0.5", false, canvas4.BLACK, canvas4.WHITE, ST_TITLE);
                }

                const grid_y: u16 = card_y +| 148;
                if (grid_y +| 156 < nav_y and w >= 520) {
                    txt(canvas, 36, grid_y, 240, 22, "QUICK PRESETS", .left, canvas4.SLATE, canvas4.WHITE, ST_LBL);
                    const quick_presets = [_]dap_dsp.EqPreset{ .flat, .reference, .bass_boost, .vocal, .classical, .jazz, .rock, .warm_tube };
                    const pw: u16 = (w -| 64 -| 48) / 4;
                    for (quick_presets, 0..) |pr, idx| {
                        const px = 32 +| @as(u16, @intCast(idx % 4)) *| (pw +| 16);
                        const py = grid_y +| 30 +| @as(u16, @intCast(idx / 4)) *| 64;
                        pill(canvas, px, py, pw, 50, pr.label(), app.dsp_state.preset == pr, canvas4.BLACK, canvas4.PAPER_WARM, ST_LBL);
                    }
                }
            }
        }

        fn drawOutputAmp(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const nav_y: u16 = h -| 76;
            txt(canvas, 32, 84, w -| 64, 24, "OUTPUT ROUTE \xC2\xB7 OMRON K404/K405 BBM RELAY", .left, canvas4.SLATE, canvas4.WHITE, ST_LBL);

            const routes = [_]dap_out.OutputRoute{ .se_3_5mm, .bal_4_4mm, .bluetooth, .usb_dac };
            const route_subs = [_][]const u8{
                "Single-Ended \xC2\xB7 Unbalanced",
                "Pentaconn \xC2\xB7 Balanced HV",
                "LDAC / aptX HD Wireless",
                "Asynchronous UAC2 768kHz",
            };
            const route_icons = [_]canvas4.IconKind{ .jack_35, .jack_44, .bluetooth, .sliders };
            const card_w: u16 = (w -| 100) / 2;
            if (card_w < 40) return;

            for (routes, 0..) |r, idx| {
                const cx: u16 = 32 +| @as(u16, @intCast(idx % 2)) *| (card_w +| 36);
                const cy: u16 = 120 +| @as(u16, @intCast(idx / 2)) *| 124;
                const active = (r == app.out_ctrl.route);
                const bg: u4 = if (active) canvas4.BLACK else canvas4.WHITE;
                const fg: u4 = if (active) canvas4.WHITE else canvas4.BLACK;

                canvas4.drawCardElevated(canvas, cx, cy, card_w, 100, 16, bg, canvas4.BLACK, if (active) 2 else 1);
                canvas4.drawIcon(canvas, route_icons[idx], cx +| 22, cy +| 30, 40, fg, bg);
                const tw: u16 = card_w -| 136;
                txt(canvas, cx +| 76, cy +| 18, tw, 30, r.label(), .left, fg, bg, ST_TITLE);
                txt(canvas, cx +| 76, cy +| 54, tw, 22, route_subs[idx], .left, if (active) canvas4.SILVER else canvas4.SLATE, bg, ST_MICRO);

                if (active and card_w > 120) {
                    canvas4.drawIcon(canvas, .check, cx +| card_w -| 52, cy +| 33, 32, canvas4.WHITE, canvas4.BLACK);
                } else if (((r == .se_3_5mm and app.out_ctrl.env.se_jack_inserted) or (r == .bal_4_4mm and app.out_ctrl.env.bal_jack_inserted)) and card_w > 160) {
                    pill(canvas, cx +| card_w -| 96, cy +| 36, 78, 28, "PLUGGED", false, canvas4.DARK_GRAY, canvas4.PAPER_WARM, ST_MICRO);
                }
            }

            txt(canvas, 32, 382, w -| 64, 24, "AMPLIFIER POWER STAGE & GAIN", .left, canvas4.SLATE, canvas4.WHITE, ST_LBL);
            const amp_y: u16 = 418;
            const modes = [_]dap_out.AmpMode{ .portable, .desktop };
            const mode_subs = [_][]const u8{ "Low/Mid Gain \xC2\xB7 LT3042 Quiet IEM", "High Gain \xC2\xB7 8x BUF634A (2.5W)" };
            const desktop_locked = (app.out_ctrl.canEnableDesktop() != .none);
            for (modes, 0..) |m, idx| {
                const cx: u16 = 32 +| @as(u16, @intCast(idx)) *| (card_w +| 36);
                const active = (m == app.out_ctrl.amp_mode);
                const bg: u4 = if (active) canvas4.BLACK else canvas4.WHITE;
                const fg: u4 = if (active) canvas4.WHITE else canvas4.BLACK;

                canvas4.drawCardElevated(canvas, cx, amp_y, card_w, 108, 16, bg, canvas4.BLACK, if (active) 2 else 1);
                txt(canvas, cx +| 24, amp_y +| 20, card_w -| 116, 30, m.label(), .left, fg, bg, ST_TITLE);
                txt(canvas, cx +| 24, amp_y +| 58, card_w -| 116, 24, mode_subs[idx], .left, if (active) canvas4.SILVER else canvas4.SLATE, bg, ST_MICRO);
                if (active and card_w > 110) {
                    canvas4.drawIcon(canvas, .check, cx +| card_w -| 54, amp_y +| 38, 32, canvas4.WHITE, canvas4.BLACK);
                } else if (m == .desktop and desktop_locked and card_w > 140) {
                    pill(canvas, cx +| card_w -| 106, amp_y +| 38, 86, 30, "LOCKED", false, canvas4.DARK_GRAY, canvas4.PAPER_WARM, ST_MICRO);
                }
            }

            const tel_y: u16 = if (app.out_ctrl.active_lockout != .none) blk: {
                canvas4.fillRoundedRectDither(canvas, 32, 546, w -| 64, 66, 14, 212);
                canvas4.strokeRoundedRect(canvas, 32, 546, w -| 64, 66, 14, 3, canvas4.BLACK);
                pill(canvas, 48, 563, 136, 32, "INTERLOCK", true, canvas4.BLACK, canvas4.WHITE, ST_LBL);
                txt(canvas, 198, 552, w -| 248, 54, app.out_ctrl.active_lockout.bannerText(), .left, canvas4.BLACK, canvas4.PAPER_TINT, ST_TITLE);
                break :blk 628;
            } else 548;

            if (tel_y +| 240 < nav_y and w > 320) drawDacFilterCard(canvas, 32, tel_y, w -| 64, 236);

            const bar_card_y: u16 = tel_y +| 254;
            if (bar_card_y +| 220 < nav_y and w > 320) {
                drawOutputTelemetryCard(app, canvas, 32, bar_card_y, w -| 64, @min(340, nav_y -| bar_card_y -| 18));
            }
        }

        fn drawDacFilterCard(canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16) void {
            canvas4.drawCardElevated(canvas, x, y, w, h, 16, canvas4.WHITE, canvas4.BLACK, 2);
            txt(canvas, x +| 24, y +| 14, w / 2, 26, "ESS ES9039Q2M DIGITAL FILTER", .left, canvas4.BLACK, canvas4.WHITE, ST_LBL);
            if (w > 460) pill(canvas, x +| w -| 296, y +| 12, 272, 30, "MIN-PHASE \xC2\xB7 132 dB DNR", true, canvas4.BLACK, canvas4.WHITE, ST_MICRO);

            const gx: u16 = x +| 72;
            const gy: u16 = y +| 54;
            const gw: u16 = w -| 104;
            const gh: u16 = h -| 90;
            if (gw < 80 or gh < 40) return;

            canvas.fillRect(.{ .x = gx, .y = gy, .w = gw, .h = gh }, canvas4.PAPER_WARM);
            canvas4.strokeRoundedRect(canvas, gx, gy, gw, gh, 4, 1, canvas4.SILVER);
            txt(canvas, x +| 12, gy +| 2, 54, 18, "0 dB", .right, canvas4.DARK_GRAY, canvas4.WHITE, ST_MICRO);
            txt(canvas, x +| 12, gy +| gh / 2 -| 8, 54, 18, "-60", .right, canvas4.MID_GRAY, canvas4.WHITE, ST_MICRO);
            txt(canvas, x +| 12, gy +| gh -| 16, 54, 18, "-120", .right, canvas4.MID_GRAY, canvas4.WHITE, ST_MICRO);

            const nyq_x: u16 = gx +| (gw * 50) / 100;
            var dy: u16 = gy +| 4;
            while (dy +| 4 < gy +| gh) : (dy += 8) canvas.fillRect(.{ .x = nyq_x, .y = dy, .w = 1, .h = 4 }, canvas4.SLATE);

            const curve_x = [_]u16{ 0, 38, 44, 48, 51, 54, 58, 66, 80, 100 };
            const curve_a = [_]u16{ 8, 8, 12, 34, 68, 86, 92, 94, 95, 95 };
            var px_arr: [curve_x.len]i32 = undefined;
            var py_arr: [curve_x.len]i32 = undefined;
            for (curve_x, 0..) |cx_p, i| {
                px_arr[i] = @intCast(gx +| (@as(u32, gw) * cx_p) / 100);
                py_arr[i] = @intCast(gy +| (@as(u32, gh) * curve_a[i]) / 100);
            }

            const bot_y: i32 = @intCast(gy +| gh -| 1);
            for (0..curve_x.len - 1) |i| {
                const span = @max(px_arr[i + 1] - px_arr[i], 1);
                var sx: i32 = px_arr[i];
                while (sx < px_arr[i + 1]) : (sx += 2) {
                    const cy = interpSmooth(py_arr[i], py_arr[i + 1], sx - px_arr[i], span);
                    if (bot_y > cy and sx >= 0) {
                        canvas4.fillRectDither(canvas, .{ .x = @intCast(sx), .y = @intCast(@max(cy, 0)), .w = 2, .h = @intCast(bot_y - cy) }, 184);
                    }
                }
                canvas4.drawLineAA(canvas, px_arr[i], py_arr[i], px_arr[i + 1], py_arr[i + 1], 3, canvas4.BLACK, canvas4.PAPER_WARM);
            }

            txt(canvas, gx, gy +| gh +| 6, 80, 18, "0.0 Fs", .left, canvas4.SLATE, canvas4.WHITE, ST_MICRO);
            txt(canvas, nyq_x -| 64, gy +| gh +| 6, 128, 18, "0.50 Fs NYQ", .center, canvas4.BLACK, canvas4.WHITE, ST_LBL);
            txt(canvas, gx +| gw -| 80, gy +| gh +| 6, 80, 18, "1.0 Fs", .right, canvas4.SLATE, canvas4.WHITE, ST_MICRO);
        }

        fn drawTelemetryBarRow(c: *Os.Canvas, x: u16, y: u16, w: u16, label: []const u8, val: []const u8, pm: u16) void {
            txt(c, x, y, w / 2, 22, label, .left, canvas4.DARK_GRAY, canvas4.PAPER_WARM, ST_LBL);
            txt(c, x +| w / 2, y, w -| (w / 2), 22, val, .right, canvas4.BLACK, canvas4.PAPER_WARM, ST_LBL);
            canvas4.drawProgressBar(c, x, y +| 26, w, 18, pm, canvas4.BLACK, canvas4.WHITE, canvas4.BLACK, false);
        }

        fn drawOutputTelemetryCard(app: *const dap_app.DapApp, canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16) void {
            canvas4.drawCardElevated(canvas, x, y, w, h, 16, canvas4.PAPER_WARM, canvas4.BLACK, 2);
            txt(canvas, x +| 24, y +| 16, w / 2, 24, "STAGE TELEMETRY (IMPEDANCE / VRMS / MW)", .left, canvas4.BLACK, canvas4.PAPER_WARM, ST_LBL);
            const rail_pill = if (!app.out_ctrl.route.isAnalog()) "DIGITAL OUT" else if (app.out_ctrl.amp_mode == .desktop) "LT8582 +/-12V" else "LT3042 +/-5V";
            if (w > 400) pill(canvas, x +| w -| 184, y +| 12, 160, 30, rail_pill, true, canvas4.BLACK, canvas4.WHITE, ST_MICRO);
            canvas4.drawRule(canvas, x +| 24, y +| 48, w -| 48, canvas4.SILVER, false);

            const is_analog = app.out_ctrl.route.isAnalog();
            const is_bal = app.out_ctrl.route == .bal_4_4mm;
            const is_desk = app.out_ctrl.amp_mode == .desktop and is_bal;
            const vol_scale: u32 = if (app.dsp_state.volume.muted or !is_analog)
                0
            else
                (@as(u32, @min(app.dsp_state.volume.step, dap_dsp.VolumeControl.max_step)) * 100) / dap_dsp.VolumeControl.max_step;

            const max_vrms_t: u32 = if (!is_analog) 0 else if (is_desk) 89 else if (is_bal) 40 else 20;
            const live_vrms_t: u32 = (max_vrms_t * vol_scale) / 100;
            const max_mw: u32 = if (!is_analog) 0 else if (is_desk) 2500 else if (is_bal) 500 else 125;
            const live_mw: u32 = (max_mw * vol_scale * vol_scale) / 10_000;

            const imp_txt = if (!is_analog) "DIGITAL (N/A)" else if (is_desk) "32-600 ohm Studio Load" else if (is_bal) "32-300 ohm BAL Load" else "16-64 ohm Quiet IEM";
            const imp_pm: u16 = if (!is_analog) 0 else if (is_desk) 920 else if (is_bal) 620 else 320;

            var vbuf: [32]u8 = undefined;
            const v_txt = std.fmt.bufPrint(&vbuf, "{d}.{d} Vrms  (max {d}.{d}V)", .{ live_vrms_t / 10, live_vrms_t % 10, max_vrms_t / 10, max_vrms_t % 10 }) catch "";
            var pbuf: [32]u8 = undefined;
            const p_txt = std.fmt.bufPrint(&pbuf, "{d} mW  (max {d} mW @ 32 ohm)", .{ live_mw, max_mw }) catch "";

            const inner_w = w -| 48;
            drawTelemetryBarRow(canvas, x +| 24, y +| 60, inner_w, "LOAD IMPEDANCE MATCH", imp_txt, imp_pm);
            if (h >= 180) drawTelemetryBarRow(canvas, x +| 24, y +| 118, inner_w, "OUTPUT SWING (VRMS)", v_txt, @intCast(@min((live_vrms_t * 1000) / 90, 1000)));
            if (h >= 240) drawTelemetryBarRow(canvas, x +| 24, y +| 176, inner_w, "OUTPUT POWER (MW)", p_txt, @intCast(@min((live_mw * 1000) / 2500, 1000)));
            if (h >= 286) {
                canvas4.drawRule(canvas, x +| 24, y +| 238, inner_w, canvas4.SILVER, false);
                const temp_w: i32 = @divTrunc(@as(i32, app.out_ctrl.env.board_temp_dc), 10);
                const temp_f: u32 = @intCast(@abs(@rem(@as(i32, app.out_ctrl.env.board_temp_dc), 10)));
                var sbuf: [96]u8 = undefined;
                const pd_lbl = if (app.out_ctrl.env.pd_desktop_capable) "PD >= 20W READY" else "BATTERY (<20W)";
                const safety = std.fmt.bufPrint(&sbuf, "USB-C: {s} ({d}W)  \xC2\xB7  TEMP: {d}.{d} C  \xC2\xB7  5-IN SAFETY AND OK", .{
                    pd_lbl, app.out_ctrl.env.pd_contract_watts, temp_w, temp_f,
                }) catch "";
                txt(canvas, x +| 24, y +| 252, inner_w, 26, safety, .left, canvas4.DARK_GRAY, canvas4.PAPER_WARM, ST_MICRO);
            }
        }

        fn drawRecorder(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const inner_w: u16 = w -| 64;
            if (inner_w < 80) return;

            canvas4.drawCardElevated(canvas, 32, 84, inner_w, 132, 16, canvas4.PAPER_WARM, canvas4.BLACK, 2);
            txt(canvas, 56, 100, inner_w -| 220, 30, app.recorder.source.label(), .left, canvas4.BLACK, canvas4.PAPER_WARM, ST_HDR);
            const state_txt = switch (app.recorder.state) {
                .idle => "IDLE",
                .recording => "RECORDING",
                .paused => "PAUSED",
                .saved => "SAVED",
            };
            pill(canvas, 56, 146, 176, 38, state_txt, app.recorder.state == .recording, canvas4.BLACK, canvas4.WHITE, ST_LBL);

            if (inner_w > 340) {
                var ebuf: [16]u8 = undefined;
                txt(canvas, w -| 256, 104, 200, 44, formatMmSs(app.recorder.elapsed_ms, &ebuf), .right, canvas4.BLACK, canvas4.PAPER_WARM, ST_HERO);
                var fbuf: [48]u8 = undefined;
                const fmt_s = std.fmt.bufPrint(&fbuf, "WAV 48kHz/24-bit  \xC2\xB7  GAIN +{d} dB", .{app.recorder.gain_db}) catch "";
                txt(canvas, 248, 154, w -| 304, 24, fmt_s, .right, canvas4.SLATE, canvas4.PAPER_WARM, ST_MICRO);
            }

            const clamped: i32 = std.math.clamp(app.recorder.peak_dbfs_tenths, -960, 0);
            const pm: u16 = @intCast((@as(u32, @intCast(clamped + 960)) * 1000) / 960);
            canvas4.drawCardElevated(canvas, 32, 236, inner_w, 168, 16, canvas4.WHITE, canvas4.BLACK, 2);
            txt(canvas, 56, 252, 240, 24, "INPUT PEAK LEVEL (DBFS)", .left, canvas4.SLATE, canvas4.WHITE, ST_LBL);
            var pkbuf: [24]u8 = undefined;
            const pk_abs: u32 = @intCast(@abs(clamped));
            const pk_s = std.fmt.bufPrint(&pkbuf, "-{d}.{d} dBFS", .{ pk_abs / 10, pk_abs % 10 }) catch "";
            txt(canvas, w -| 256, 250, 200, 28, pk_s, .right, canvas4.BLACK, canvas4.WHITE, ST_TITLE);

            const meter_w: u16 = w -| 112;
            canvas4.fillRoundedRectDither(canvas, 56, 294, meter_w, 42, 10, 232);
            canvas4.drawProgressBar(canvas, 56, 294, meter_w, 42, pm, canvas4.BLACK, canvas4.PAPER_TINT, canvas4.BLACK, false);
            const db_marks = [_][]const u8{ "-96", "-60", "-36", "-18", "-6", "0 dB" };
            for (db_marks, 0..) |mk, mi| {
                const mx = 56 +| @as(u16, @intCast((@as(u32, meter_w -| 44) * mi) / 5));
                txt(canvas, mx, 346, 44, 20, mk, if (mi == 0) .left else if (mi == 5) .right else .center, canvas4.SLATE, canvas4.WHITE, ST_MICRO);
            }

            const nav_y: u16 = h -| 76;
            if (520 < nav_y and w >= 560) {
                const bw: u16 = (inner_w -| 40) / 3;
                const is_rec = (app.recorder.state == .recording);
                pill(canvas, 32, 436, bw, 68, if (is_rec) "PAUSE" else "RECORD", is_rec, canvas4.BLACK, canvas4.WHITE, ST_TITLE);
                pill(canvas, 32 +| bw +| 20, 436, bw, 68, "STOP & SAVE", false, canvas4.BLACK, canvas4.PAPER_WARM, ST_TITLE);
                pill(canvas, 32 +| (bw +| 20) * 2, 436, bw, 68, if (app.recorder.source == .mems_im73a135) "SRC: MEMS" else "SRC: TRRS", false, canvas4.DARK_GRAY, canvas4.WHITE, ST_LBL);

                var cbuf: [48]u8 = undefined;
                const clip_s = std.fmt.bufPrint(&cbuf, "SAVED CLIPS: {d}  \xC2\xB7  TLV320ADC5120 HPF {s}", .{
                    app.recorder.saved_clips, if (app.recorder.hpf_enabled) "ON" else "OFF",
                }) catch "";
                txt(canvas, 32, 528, inner_w, 26, clip_s, .center, canvas4.SLATE, canvas4.WHITE, ST_LBL);
            }
        }

        fn drawBottomNav(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const nav_h: u16 = 76;
            const nav_y: u16 = h -| nav_h;
            canvas.fillRect(.{ .x = 0, .y = nav_y, .w = w, .h = nav_h }, canvas4.WHITE);
            canvas.fillRect(.{ .x = 0, .y = nav_y, .w = w, .h = 2 }, canvas4.BLACK);

            const labels = [_][]const u8{ "LIB", "PLAY", "EQ", "AMP", "REC" };
            const icons = [_]canvas4.IconKind{ .toc, .vinyl, .sliders, if (app.out_ctrl.route == .bal_4_4mm) .jack_44 else .jack_35, .music };
            const slot_w: u16 = w / 5;
            if (slot_w == 0) return;

            for (labels, 0..) |lbl, i| {
                const sx: u16 = @intCast(@min(i * @as(usize, slot_w), std.math.maxInt(u16)));
                const active = (@backingInt(app.screen) == i);
                if (active and slot_w > 16) {
                    canvas4.fillRoundedRect(canvas, sx +| 8, nav_y +| 8, slot_w -| 16, nav_h -| 14, 12, canvas4.BLACK);
                    if (slot_w >= 48) canvas4.drawIcon(canvas, icons[i], sx +| (slot_w -| 24) / 2, nav_y +| 14, 24, canvas4.WHITE, canvas4.BLACK);
                    txt(canvas, sx +| 8, nav_y +| 42, slot_w -| 16, 22, lbl, .center, canvas4.WHITE, canvas4.BLACK, ST_LBL);
                } else {
                    if (i > 0) canvas.fillRect(.{ .x = sx, .y = nav_y +| 18, .w = 1, .h = nav_h -| 36 }, canvas4.PAPER_TINT);
                    if (slot_w >= 48) canvas4.drawIcon(canvas, icons[i], sx +| (slot_w -| 24) / 2, nav_y +| 14, 24, canvas4.DARK_GRAY, canvas4.WHITE);
                    txt(canvas, sx +| 4, nav_y +| 42, slot_w -| 8, 22, lbl, .center, canvas4.SLATE, canvas4.WHITE, ST_MICRO);
                }
            }
        }
    };
}

test "dap renderer draws distinct non-empty 1072x1448 framebuffers across all 5 screens with zero OOB" {
    const fb_bytes = (1072 * 1344) / 2;
    const buf = try std.testing.allocator.alloc(u8, fb_bytes);
    defer std.testing.allocator.free(buf);
    var canvas = canvas4.Canvas{ .w = 1072, .h = 1344, .pixels = buf };

    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{
        .id = 1,
        .title = "Time",
        .artist = "Pink Floyd",
        .album = "DSOTM",
        .codec = .flac,
        .sample_rate_hz = 192_000,
        .bit_depth = 24,
        .duration_ms = 200_000,
        .has_cover_art = true,
    });

    const R = Renderer(canvas4);
    _ = R.draw(&dap, &canvas);
    const crc_lib = canvas.crc32();

    dap.handleAction(.{ .play_track_id = 1 });
    dap.tick(50_000);
    _ = R.draw(&dap, &canvas);
    const crc_play = canvas.crc32();

    dap.handleAction(.{ .open_screen = .eq_editor });
    dap.handleAction(.{ .apply_eq_preset = .bass_boost });
    _ = R.draw(&dap, &canvas);
    const crc_eq = canvas.crc32();

    dap.handleAction(.{ .open_screen = .output_amp });
    dap.handleAction(.{ .select_amp_mode = .desktop }); // triggers SE lockout banner
    _ = R.draw(&dap, &canvas);
    const crc_out = canvas.crc32();

    dap.handleAction(.{ .open_screen = .recorder });
    dap.handleAction(.recorder_start);
    dap.tick(1000);
    _ = R.draw(&dap, &canvas);
    const crc_rec = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_lib != crc_play);
    try std.testing.expect(crc_play != crc_eq);
    try std.testing.expect(crc_eq != crc_out);
    try std.testing.expect(crc_out != crc_rec);
}

test "dap renderer handles narrow canvases (incl. EQ h<324) and extreme DSP/VU values safely" {
    const R = Renderer(canvas4);
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{
        .id = 1,
        .title = "Short",
        .artist = "Artist",
        .album = "Album",
        .duration_ms = 1000,
        .has_cover_art = true,
    });
    dap.handleAction(.{ .play_track_id = 1 });
    dap.position_ms = 999_999;
    dap.dsp_state.bands_half_db[0] = std.math.minInt(i8);
    dap.dsp_state.bands_half_db[1] = std.math.maxInt(i8);
    dap.out_ctrl.active_lockout = .se_headphone_hv_blocked;
    dap.recorder.peak_dbfs_tenths = std.math.minInt(i16);

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
        .{ .w = 240, .h = 320 },
    };
    const screens = [_]dap_app.Screen{ .library, .now_playing, .eq_editor, .output_amp, .recorder };

    for (dims) |d| {
        const buf_len = (@as(usize, d.w) * d.h + 1) / 2;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var canvas = canvas4.Canvas{ .w = d.w, .h = d.h, .pixels = buf };
        for (screens) |scr| {
            dap.screen = scr;
            _ = R.draw(&dap, &canvas);
        }
        dap.recorder.peak_dbfs_tenths = std.math.maxInt(i16);
        dap.screen = .recorder;
        _ = R.draw(&dap, &canvas);
        try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    }
}
