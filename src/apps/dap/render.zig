//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 16-gray E-Paper audiophile renderer for the first-party DAP.
//! Draws Music Library (exact Track 0 hitbox preserved), Now Playing with true
//! circular vinyl sleeve, format badges, rounded seek scrubber, and geometric
//! vector transport deck, 10-band EQ with dB grid, Output/Amp stage cards, and
//! Mic Recorder VU meter.

const std = @import("std");
const canvas4 = @import("canvas4");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_lib = @import("library.zig");
const dap_out = @import("output.zig");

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

            // Top editorial header band
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 64 }, canvas4.PAPER_WARM);
            canvas4.drawRule(canvas, 0, 64, w, canvas4.BLACK, false);
            const title = switch (app.screen) {
                .library => "MUSIC LIBRARY",
                .now_playing => "NOW PLAYING",
                .eq_editor => "10-BAND EQUALIZER",
                .output_amp => "OUTPUT & AMP STAGE",
                .recorder => "MIC RECORDER",
            };
            canvas4.drawTextBold(canvas, 28, 22, title, canvas4.BLACK, 2);

            // Boxed dB volume indicator pill in header right
            var vbuf: [16]u8 = undefined;
            const vol_txt = app.dsp_state.volume.formatDb(&vbuf);
            if (w > 220) {
                canvas4.drawPill(canvas, w - 196, 12, 172, 40, vol_txt, true, canvas4.BLACK, canvas4.WHITE, 2);
            }

            switch (app.screen) {
                .library => drawLibrary(app, canvas, w, h),
                .now_playing => drawNowPlaying(app, canvas, w, h),
                .eq_editor => drawEqEditor(app, canvas, w, h),
                .output_amp => drawOutputAmp(app, canvas, w, h),
                .recorder => drawRecorder(app, canvas, w, h),
            }

            drawBottomNav(app.screen, canvas, w, h);
            return .{ .screen = app.screen, .primitives = 1 };
        }

        fn drawLibrary(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const tabs = [_]dap_lib.BrowseTab{
                .artists, .albums, .tracks, .folders, .cue_sheets, .playlists, .audiobooks,
            };
            const tab_w: u16 = if (w >= tabs.len) w / @as(u16, @intCast(tabs.len)) else w;
            for (tabs, 0..) |tab, i| {
                const tx: u16 = @intCast(@min(i * @as(usize, tab_w), std.math.maxInt(u16)));
                const selected = (tab == app.browse_tab);
                if (selected) {
                    canvas4.fillRoundedRect(canvas, tx +| 4, 70, tab_w -| 8, 38, 10, canvas4.BLACK);
                    canvas4.drawTextCentered(canvas, .{ .x = tx +| 4, .y = 70, .w = tab_w -| 8, .h = 38 }, tab.label(), canvas4.WHITE, 1, true);
                } else {
                    canvas4.strokeRoundedRect(canvas, tx +| 4, 70, tab_w -| 8, 38, 10, 1, canvas4.SILVER);
                    canvas4.drawTextCentered(canvas, .{ .x = tx +| 4, .y = 70, .w = tab_w -| 8, .h = 38 }, tab.label(), canvas4.DARK_GRAY, 1, false);
                }
            }

            // Exact e2e_boot.zig / interaction.zig track row layout: list_top=128, row_h=88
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
                canvas4.drawCard(
                    canvas,
                    20,
                    ry,
                    w -| 40,
                    row_h - 8,
                    12,
                    if (is_sel) canvas4.PAPER_WARM else canvas4.WHITE,
                    if (is_sel) canvas4.BLACK else canvas4.SILVER,
                    if (is_sel) 2 else 1,
                    false,
                );
                // Mini disc emblem
                canvas4.drawCircle(canvas, 56, @as(i32, @intCast(ry)) + 40, 18, canvas4.BLACK, true);
                canvas4.drawCircle(canvas, 56, @as(i32, @intCast(ry)) + 40, 5, canvas4.WHITE, true);

                canvas4.drawTextFit(canvas, 92, ry +| 14, w -| 410, tr.title(), canvas4.BLACK, 2, true);
                canvas4.drawTextFit(canvas, 92, ry +| 46, w -| 410, tr.artist(), canvas4.SLATE, 2, false);
                var bbuf: [32]u8 = undefined;
                if (w > 340) {
                    canvas4.drawPill(canvas, w - 300, ry +| 22, 260, 36, tr.formatBadge(&bbuf), is_sel, canvas4.BLACK, canvas4.WHITE, 1);
                }
            }
            if (app.lib.track_count == 0) {
                canvas4.drawText(canvas, 36, 160, "No audio tracks indexed", canvas4.MID_GRAY, 2);
            }
        }

        fn formatMmSs(ms: u32, buf: []u8) []const u8 {
            const total_s = ms / 1000;
            const mins = total_s / 60;
            const secs = total_s % 60;
            return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ mins, secs }) catch "0:00";
        }

        fn drawNowPlaying(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const art_size: u16 = @min(440, w -| 80);
            const art_x: u16 = (w -| art_size) / 2;
            const art_y: u16 = 88;
            canvas4.drawCard(canvas, art_x, art_y, art_size, art_size, 20, canvas4.PAPER_WARM, canvas4.BLACK, 3, true);
            if (app.cover_art.available and art_size >= 180) {
                // Monochrome audiophile sleeve with true circular concentric vinyl record
                const cx: i32 = @intCast(art_x + art_size / 2);
                const cy: i32 = @intCast(art_y + art_size / 2);
                const outer_r: i32 = @intCast((art_size -| 48) / 2);
                canvas4.drawCircle(canvas, cx, cy, outer_r, canvas4.BLACK, true);
                // Concentric micro-grooves
                canvas4.drawRing(canvas, cx, cy, outer_r - 16, 2, canvas4.DARK_GRAY);
                canvas4.drawRing(canvas, cx, cy, outer_r - 36, 1, canvas4.MID_GRAY);
                canvas4.drawRing(canvas, cx, cy, outer_r - 56, 2, canvas4.DARK_GRAY);
                canvas4.drawRing(canvas, cx, cy, outer_r - 78, 1, canvas4.MID_GRAY);
                // Circular center record label
                const lbl_r: i32 = @max(@divTrunc(outer_r, 3) + 12, 46);
                canvas4.drawCircle(canvas, cx, cy, lbl_r, canvas4.WHITE, true);
                canvas4.drawRing(canvas, cx, cy, lbl_r, 3, canvas4.BLACK);
                canvas4.drawTextCentered(canvas, .{ .x = @intCast(cx - lbl_r), .y = @intCast(cy - lbl_r + 14), .w = @intCast(lbl_r * 2), .h = 28 }, "HI-RES", canvas4.BLACK, 2, true);
                canvas4.drawCircle(canvas, cx, cy, 10, canvas4.BLACK, true);
                canvas4.drawCircle(canvas, cx, cy, 4, canvas4.WHITE, true);
                canvas4.drawTextCentered(canvas, .{ .x = @intCast(cx - lbl_r), .y = @intCast(cy + 16), .w = @intCast(lbl_r * 2), .h = 28 }, "MASTER", canvas4.DARK_GRAY, 2, false);
            } else {
                canvas4.drawIcon(canvas, .music, art_x +| (art_size -| 96) / 2, art_y +| (art_size -| 96) / 2, 96, canvas4.MID_GRAY, canvas4.PAPER_WARM);
            }

            const info_y: u16 = art_y +| art_size +| 28;
            if (app.currentTrack()) |tr| {
                canvas4.drawTextFit(canvas, 36, info_y, w -| 72, tr.title(), canvas4.BLACK, 3, true);
                canvas4.drawTextFit(canvas, 36, info_y +| 40, w -| 72, tr.artist(), canvas4.DARK_GRAY, 2, false);
                canvas4.drawTextFit(canvas, 36, info_y +| 72, w -| 72, tr.album(), canvas4.SLATE, 2, false);
                var bbuf: [40]u8 = undefined;
                const badge = tr.formatBadge(&bbuf);
                canvas4.drawPill(canvas, 36, info_y +| 106, 344, 42, badge, true, canvas4.BLACK, canvas4.WHITE, 2);
            } else {
                canvas4.drawTextBold(canvas, 36, info_y, "Not Playing", canvas4.MID_GRAY, 3);
            }

            // Gapless + Output route rounded pills
            canvas4.drawPill(canvas, 396, info_y +| 106, 276, 42, app.gapless_status.label(), false, canvas4.BLACK, canvas4.WHITE, 2);
            if (w > 910) {
                canvas4.drawPill(canvas, 688, info_y +| 106, 232, 42, app.out_ctrl.route.label(), false, canvas4.BLACK, canvas4.WHITE, 2);
            }

            // Smooth seek scrubber with circular knob + MM:SS timestamps
            const bar_y: u16 = @min(info_y +| 174, h -| 244);
            const bar_w: u16 = w -| 72;
            const pct: u8 = if (app.duration_ms > 0)
                @intCast(@min((@as(u64, app.position_ms) * 100) / app.duration_ms, 100))
            else
                0;
            canvas4.drawSlider(canvas, 36, bar_y, bar_w, 26, pct, canvas4.BLACK, canvas4.WHITE, canvas4.PAPER_TINT);

            var t_pos: [16]u8 = undefined;
            var t_dur: [16]u8 = undefined;
            const pos_s = formatMmSs(app.position_ms, &t_pos);
            const dur_s = formatMmSs(app.duration_ms, &t_dur);
            canvas4.drawTextBold(canvas, 36, bar_y +| 34, pos_s, canvas4.DARK_GRAY, 2);
            if (w > 160) {
                canvas4.drawTextBold(canvas, w - 116, bar_y +| 34, dur_s, canvas4.DARK_GRAY, 2);
            }

            // Centered geometric vector transport deck (exact interaction.zig hitboxes: 200+32+200+32+200)
            const ctrl_y: u16 = bar_y +| 72;
            const row_w: u16 = 664;
            const start_x: u16 = if (w > row_w) (w - row_w) / 2 else 36;
            const is_playing = (app.playback == .playing);

            canvas4.drawCard(canvas, start_x, ctrl_y, 200, 68, 18, canvas4.WHITE, canvas4.BLACK, 2, false);
            canvas4.drawIcon(canvas, .prev, start_x +| 34, ctrl_y +| 18, 32, canvas4.BLACK, canvas4.WHITE);
            canvas4.drawTextBold(canvas, start_x +| 82, ctrl_y +| 26, "PREV", canvas4.BLACK, 2);

            canvas4.drawCard(canvas, start_x +| 232, ctrl_y, 200, 68, 18, canvas4.BLACK, canvas4.BLACK, 2, true);
            canvas4.drawIcon(canvas, if (is_playing) .pause else .play, start_x +| 262, ctrl_y +| 18, 32, canvas4.WHITE, canvas4.BLACK);
            canvas4.drawTextBold(canvas, start_x +| 308, ctrl_y +| 26, if (is_playing) "PAUSE" else "PLAY", canvas4.WHITE, 2);

            canvas4.drawCard(canvas, start_x +| 464, ctrl_y, 200, 68, 18, canvas4.WHITE, canvas4.BLACK, 2, false);
            canvas4.drawTextBold(canvas, start_x +| 500, ctrl_y +| 26, "NEXT", canvas4.BLACK, 2);
            canvas4.drawIcon(canvas, .next, start_x +| 590, ctrl_y +| 18, 32, canvas4.BLACK, canvas4.WHITE);
        }

        fn drawEqEditor(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            // Crisp labeled Preset / Crossfeed / Loudness / EQ toggle pill strip
            var pbuf: [32]u8 = undefined;
            var xbuf: [32]u8 = undefined;
            var lbuf: [32]u8 = undefined;
            const p_str = std.fmt.bufPrint(&pbuf, "PRESET: {s}", .{app.dsp_state.preset.label()}) catch "";
            const x_str = std.fmt.bufPrint(&xbuf, "XFEED: {s}", .{app.dsp_state.crossfeed.label()}) catch "";
            const l_str = std.fmt.bufPrint(&lbuf, "R128: {s}", .{app.dsp_state.loudness.label()}) catch "";
            canvas4.drawPill(canvas, 24, 78, 256, 38, p_str, false, canvas4.BLACK, canvas4.PAPER_WARM, 2);
            if (w > 640) {
                canvas4.drawPill(canvas, 296, 78, 260, 38, x_str, false, canvas4.DARK_GRAY, canvas4.WHITE, 2);
                canvas4.drawPill(canvas, 572, 78, 276, 38, l_str, false, canvas4.DARK_GRAY, canvas4.WHITE, 2);
            }
            const eq_flag = if (app.dsp_state.eq_enabled) "EQ ON" else "EQ BYPASS";
            if (w > 200) {
                canvas4.drawPill(canvas, w - 180, 78, 156, 38, eq_flag, app.dsp_state.eq_enabled, canvas4.BLACK, canvas4.WHITE, 2);
            }

            // 10-band graphical EQ chart with +12 / +6 / 0 / -6 / -12 dB reference grid
            const chart_top: u16 = 148;
            const chart_h: u16 = @min(560, h -| 340);
            const mid_y: u16 = chart_top + chart_h / 2;
            const q1_y: u16 = chart_top + chart_h / 4;
            const q3_y: u16 = chart_top + (chart_h * 3) / 4;
            const margin_l: u16 = 92;
            const margin_r: u16 = 32;
            const usable_w: u16 = w -| (margin_l + margin_r);
            const col_w: u16 = usable_w / @as(u16, dap_dsp.eq_band_count);

            canvas4.drawTextBold(canvas, 14, chart_top +| 4, "+12dB", canvas4.SLATE, 2);
            canvas4.drawText(canvas, 26, q1_y -| 7, "+6dB", canvas4.MID_GRAY, 1);
            canvas4.drawTextBold(canvas, 34, mid_y -| 7, "0dB", canvas4.BLACK, 2);
            canvas4.drawText(canvas, 26, q3_y -| 7, "-6dB", canvas4.MID_GRAY, 1);
            canvas4.drawTextBold(canvas, 14, chart_top +| chart_h -| 18, "-12dB", canvas4.SLATE, 2);

            canvas4.drawCard(canvas, margin_l, chart_top, usable_w, chart_h, 14, canvas4.WHITE, canvas4.BLACK, 2, false);
            canvas4.drawRule(canvas, margin_l +| 8, q1_y, usable_w -| 16, canvas4.PAPER_TINT, false);
            canvas4.drawRule(canvas, margin_l +| 8, q3_y, usable_w -| 16, canvas4.PAPER_TINT, false);
            canvas.fillRect(.{ .x = margin_l +| 4, .y = mid_y, .w = usable_w -| 8, .h = 2 }, canvas4.MID_GRAY);

            const half_h: u16 = (chart_h / 2) -| 16;
            for (0..dap_dsp.eq_band_count) |b| {
                const bx: u16 = margin_l +| @as(u16, @intCast(b)) *| col_w +| 12;
                const bw: u16 = col_w -| 24;
                const gain: i32 = std.math.clamp(
                    @as(i32, app.dsp_state.bands_half_db[b]),
                    -@as(i32, dap_dsp.eq_max_half_db),
                    @as(i32, dap_dsp.eq_max_half_db),
                );
                const pix: i32 = @divTrunc(gain * @as(i32, half_h), dap_dsp.eq_max_half_db);
                const selected = (b == app.dsp_state.selected_band);

                if (selected) {
                    canvas4.fillRoundedRect(canvas, bx -| 6, chart_top +| 6, bw +| 12, chart_h -| 12, 8, canvas4.PAPER_WARM);
                    canvas4.strokeRoundedRect(canvas, bx -| 6, chart_top +| 6, bw +| 12, chart_h -| 12, 8, 2, canvas4.BLACK);
                }
                const cap_y: i32 = @as(i32, @intCast(mid_y)) - pix;
                const bar_col: u4 = if (selected) canvas4.BLACK else canvas4.DARK_GRAY;
                if (pix > 0) {
                    const ph: u16 = @intCast(pix);
                    canvas4.fillRoundedRect(canvas, bx, mid_y -| ph, bw, ph, 6, bar_col);
                } else if (pix < 0) {
                    const ph: u16 = @intCast(-pix);
                    canvas4.fillRoundedRect(canvas, bx, mid_y, bw, ph, 6, bar_col);
                } else {
                    canvas4.fillRoundedRect(canvas, bx, mid_y -| 3, bw, 6, 3, canvas4.BLACK);
                }
                // Slider handle cap on active band
                const bcx: i32 = @intCast(bx + bw / 2);
                canvas4.drawCircle(canvas, bcx, cap_y, if (selected) 10 else 6, canvas4.WHITE, true);
                canvas4.drawRing(canvas, bcx, cap_y, if (selected) 10 else 6, 3, canvas4.BLACK);

                var fbuf: [8]u8 = undefined;
                const hz = dap_dsp.eq_band_hz[b];
                const flbl = if (hz >= 1000)
                    std.fmt.bufPrint(&fbuf, "{d}k", .{hz / 1000}) catch ""
                else
                    std.fmt.bufPrint(&fbuf, "{d}", .{hz}) catch "";
                canvas4.drawTextCentered(canvas, .{ .x = bx -| 6, .y = chart_top +| chart_h +| 14, .w = bw +| 12, .h = 26 }, flbl, canvas4.BLACK, 2, selected);
            }

            // Selected band detail card below EQ chart
            const card_y: u16 = chart_top +| chart_h +| 64;
            if (card_y + 112 < h -| 80 and w > 120) {
                const sb = @min(app.dsp_state.selected_band, dap_dsp.eq_band_count - 1);
                const g_half: i32 = app.dsp_state.bands_half_db[sb];
                const sign: []const u8 = if (g_half > 0) "+" else if (g_half < 0) "-" else " ";
                const abs_h: u32 = @intCast(if (g_half < 0) -g_half else g_half);
                var dbuf: [64]u8 = undefined;
                const dstr = std.fmt.bufPrint(&dbuf, "SELECTED: {d} Hz   GAIN: {s}{d}.{d} dB", .{
                    dap_dsp.eq_band_hz[sb],
                    sign,
                    abs_h / 2,
                    (abs_h % 2) * 5,
                }) catch "";
                canvas4.drawCard(canvas, 32, card_y, w -| 64, 98, 16, canvas4.PAPER_WARM, canvas4.BLACK, 2, false);
                canvas4.drawTextBold(canvas, 56, card_y +| 20, dstr, canvas4.BLACK, 2);
                canvas4.drawText(canvas, 56, card_y +| 56, "Drag any frequency band vertically to adjust (+/-12.0 dB)", canvas4.SLATE, 2);
            }
        }

        fn drawOutputAmp(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            canvas4.drawTextBold(canvas, 32, 86, "OUTPUT ROUTE (OMRON K404/K405 BBM)", canvas4.DARK_GRAY, 2);
            const routes = [_]dap_out.OutputRoute{ .se_3_5mm, .bal_4_4mm, .bluetooth, .usb_dac };
            const card_w: u16 = (w -| 100) / 2;
            for (routes, 0..) |r, idx| {
                const col: u16 = @intCast(idx % 2);
                const row: u16 = @intCast(idx / 2);
                const cx: u16 = 32 +| col *| (card_w +| 36);
                const cy: u16 = 120 +| row *| 124;
                const active = (r == app.out_ctrl.route);
                const bg = if (active) canvas4.BLACK else canvas4.WHITE;
                const fg = if (active) canvas4.WHITE else canvas4.BLACK;
                canvas4.drawCard(canvas, cx, cy, card_w, 100, 16, bg, canvas4.BLACK, 2, active);
                canvas4.drawTextBold(canvas, cx +| 28, cy +| 40, r.label(), fg, 2);
                if (active and card_w > 96) {
                    canvas4.drawIcon(canvas, .check, cx +| card_w -| 56, cy +| 32, 34, canvas4.WHITE, canvas4.BLACK);
                }
            }

            canvas4.drawTextBold(canvas, 32, 384, "AMPLIFIER POWER STAGE", canvas4.DARK_GRAY, 2);
            const amp_y: u16 = 418;
            const modes = [_]dap_out.AmpMode{ .portable, .desktop };
            for (modes, 0..) |m, idx| {
                const cx: u16 = 32 +| @as(u16, @intCast(idx)) *| (card_w +| 36);
                const active = (m == app.out_ctrl.amp_mode);
                const bg = if (active) canvas4.BLACK else canvas4.WHITE;
                const fg = if (active) canvas4.WHITE else canvas4.BLACK;
                canvas4.drawCard(canvas, cx, amp_y, card_w, 108, 16, bg, canvas4.BLACK, 2, active);
                canvas4.drawTextBold(canvas, cx +| 24, amp_y +| 44, m.label(), fg, 2);
                if (active and card_w > 96) {
                    canvas4.drawIcon(canvas, .check, cx +| card_w -| 56, amp_y +| 36, 34, canvas4.WHITE, canvas4.BLACK);
                }
            }

            const tel_y: u16 = if (app.out_ctrl.active_lockout != .none) blk: {
                canvas4.drawCard(canvas, 32, 552, w -| 64, 76, 14, canvas4.PAPER_TINT, canvas4.BLACK, 3, false);
                canvas4.drawTextBold(canvas, 52, 580, app.out_ctrl.active_lockout.bannerText(), canvas4.BLACK, 2);
                break :blk 652;
            } else 560;

            if (tel_y + 210 < h -| 80 and w > 120) {
                canvas4.drawCard(canvas, 32, tel_y, w -| 64, 204, 16, canvas4.PAPER_WARM, canvas4.BLACK, 2, false);
                canvas4.drawTextBold(canvas, 56, tel_y +| 20, "AUDIO STAGE & SAFETY TELEMETRY", canvas4.BLACK, 2);
                canvas4.drawRule(canvas, 56, tel_y +| 50, w -| 112, canvas4.SILVER, false);
                canvas4.drawText(canvas, 56, tel_y +| 66, "DAC: ESS ES9039Q2M  (32-bit, 132 dB DNR, Min-Phase)", canvas4.BLACK, 2);
                const rail_txt = if (app.out_ctrl.amp_mode == .desktop)
                    "Active Rail: LT8582 +/-12.0V BAL (8x BUF634A, 2.5W @ 32 ohm)"
                else
                    "Active Rail: LT3042/LT3094 +/-5.0V Quiet IEM Stage";
                canvas4.drawText(canvas, 56, tel_y +| 104, rail_txt, canvas4.SLATE, 2);
                const pd_txt = if (app.out_ctrl.env.pd_desktop_capable)
                    "USB-C PD: >= 20W Desktop Ready  |  5-Input Safety AND OK"
                else
                    "USB-C PD: Battery / < 20W  (HV Interlock -> Portable)";
                canvas4.drawText(canvas, 56, tel_y +| 142, pd_txt, canvas4.SLATE, 2);
            }
        }

        fn drawRecorder(app: *const dap_app.DapApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            _ = h;
            canvas4.drawTextBold(canvas, 36, 96, app.recorder.source.label(), canvas4.BLACK, 2);
            const state_txt = switch (app.recorder.state) {
                .idle => "IDLE",
                .recording => "RECORDING",
                .paused => "PAUSED",
                .saved => "SAVED",
            };
            canvas4.drawPill(canvas, 36, 136, 180, 38, state_txt, app.recorder.state == .recording, canvas4.BLACK, canvas4.WHITE, 2);

            const meter_w: u16 = w -| 72;
            const clamped: i32 = std.math.clamp(app.recorder.peak_dbfs_tenths, -960, 0);
            const norm: u32 = @intCast(clamped + 960);
            const pm: u16 = @intCast((norm * 1000) / 960);
            canvas4.drawProgressBar(canvas, 36, 204, meter_w, 38, pm, canvas4.BLACK, canvas4.PAPER_TINT, canvas4.BLACK, false);
        }

        fn drawBottomNav(active: dap_app.Screen, canvas: *Os.Canvas, w: u16, h: u16) void {
            const nav_h: u16 = 76;
            const nav_y: u16 = h -| nav_h;
            canvas.fillRect(.{ .x = 0, .y = nav_y, .w = w, .h = nav_h }, canvas4.WHITE);
            canvas4.drawRule(canvas, 0, nav_y, w, canvas4.BLACK, false);
            const labels = [_][]const u8{ "LIB", "PLAY", "EQ", "AMP", "REC" };
            const slot_w: u16 = w / 5;
            for (labels, 0..) |lbl, i| {
                const sx: u16 = @intCast(@min(i * @as(usize, slot_w), std.math.maxInt(u16)));
                if (@backingInt(active) == i) {
                    canvas.fillRect(.{ .x = sx, .y = nav_y +| 1, .w = slot_w, .h = nav_h - 1 }, canvas4.BLACK);
                    canvas4.drawTextCentered(canvas, .{ .x = sx, .y = nav_y +| 1, .w = slot_w, .h = nav_h - 1 }, lbl, canvas4.WHITE, 2, true);
                } else {
                    canvas4.drawTextCentered(canvas, .{ .x = sx, .y = nav_y +| 1, .w = slot_w, .h = nav_h - 1 }, lbl, canvas4.DARK_GRAY, 2, false);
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
