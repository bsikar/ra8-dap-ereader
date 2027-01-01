//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Secondary panels for the DAP renderer: Output/Amp routing,
//! DAC digital filter roll-off plot, live signal telemetry, and Field Recorder.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_out = @import("output.zig");
const dap_layout = @import("layout.zig");
const lib_nav_mod = @import("library_nav.zig");
const dap_render = @import("render.zig");

const Color = ui_gfx.Color;
const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;
const FontRole = ui_gfx.FontRole;

const txt = dap_render.txt;
const pill = dap_render.pill;
const fillAreaTone = dap_render.fillAreaTone;
const formatMmSs = dap_render.formatMmSs;
const formatElapsed = dap_render.formatElapsed;
const interpSmooth = dap_render.interpSmooth;

pub noinline fn drawOutputAmp(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    txt(ctx, lo.amp_route_hdr, .caption, "OUTPUT ROUTE", .left, th.muted, th.bg);

    const routes = [_]dap_out.OutputRoute{ .se_3_5mm, .bal_4_4mm, .bluetooth, .usb_dac };
    var bt_sub_buf: [48]u8 = undefined;
    const bt_sub: []const u8 = if (app.out_ctrl.signal.btPeerName()) |pn| blk: {
        var bw = ui_gfx.fmt.SliceWriter.init(&bt_sub_buf);
        bw.writeSlice(pn);
        if (app.out_ctrl.signal.bt_codec.label()) |cl| {
            bw.writeSlice(" - ");
            bw.writeSlice(cl);
        }
        break :blk bw.written();
    } else if (app.out_ctrl.signal.bt_codec.label()) |cl| cl else "Tap to connect BT";
    const route_subs = [_][]const u8{
        "Headphones (SE)",
        "Balanced (4.4mm)",
        bt_sub,
        "Desktop USB-DAC",
    };
    const route_icons = [_]ui_gfx.IconKind{ .jack_35, .jack_44, .bluetooth, .sliders };
    for (routes, 0..) |r, idx| {
        const c = lo.amp_routes[idx];
        if (c.isEmpty()) continue;
        const active = (r == app.out_ctrl.route);
        const bg = if (active) th.accent else th.bg;
        const fg = if (active) th.accent_fg else th.ink;
        const sub_c = if (active) Color.blend(th.accent_fg, th.accent, 190) else th.muted;

        ui_gfx.drawCardElevated(ctx.surf, c, th.radius_card, bg, th.border_strong, if (active) th.card_elevation else 1);
        const isz: u16 = if (lo.compact) 26 else 40;
        ui_gfx.drawIcon(ctx.surf, route_icons[idx], c.x +| 16, c.y +| (c.h -| isz) / 2, isz, fg, bg);

        const tx = c.x +| isz +| 28;
        const tw = c.w -| (isz +| 76);
        txt(ctx, Rect.init(tx, c.y +| (if (lo.compact) @as(u16, 12) else 22), tw, 28), if (lo.compact) .caption else .body, r.label(), .left, fg, bg);
        if (c.h >= 60) {
            txt(ctx, Rect.init(tx, c.y +| (if (lo.compact) @as(u16, 38) else 54), tw, 22), .caption, route_subs[idx], .left, sub_c, bg);
        }
        if (active and c.w > 120) {
            const csz: u16 = if (lo.compact) 20 else 32;
            ui_gfx.drawIcon(ctx.surf, .check, c.right() -| csz -| 16, c.y +| (c.h -| csz) / 2, csz, fg, bg);
        } else if (((r == .se_3_5mm and app.out_ctrl.env.se_jack_inserted) or (r == .bal_4_4mm and app.out_ctrl.env.bal_jack_inserted)) and c.w > 220) {
            pill(ctx, Rect.init(c.right() -| 96, c.y +| (c.h -| 28) / 2, 80, 28), .caption, "PLUGGED", false, th.muted, th.surface);
        }
    }

    txt(ctx, lo.amp_mode_hdr, .caption, "AMPLIFIER GAIN", .left, th.muted, th.bg);
    if (!lo.amp_lineout_pill.isEmpty()) {
        const lo_on = app.out_ctrl.fixed_line_out;
        pill(ctx, lo.amp_lineout_pill, .caption, if (lo_on) "LINE OUT: 0 dB ON" else "FIXED LINE OUT", lo_on, if (lo_on) th.danger else th.border_strong, if (lo_on) th.accent_fg else th.bg);
    }
    const modes = [_]dap_out.AmpMode{ .portable, .desktop };
    const desktop_hint = if (app.out_ctrl.canEnableDesktop() != .none)
        app.out_ctrl.canEnableDesktop().bannerText()
    else
        "Desktop +/-12V High Gain";
    const mode_subs = [_][]const u8{ "Portable +/-5V (Low/High Gain)", desktop_hint };
    const desktop_locked = (app.out_ctrl.canEnableDesktop() != .none);
    for (modes, 0..) |m, idx| {
        const c = lo.amp_modes[idx];
        if (c.isEmpty()) continue;
        const active = (m == app.out_ctrl.amp_mode);
        const bg = if (active) th.accent else th.bg;
        const fg = if (active) th.accent_fg else th.ink;
        const sub_c = if (active) Color.blend(th.accent_fg, th.accent, 190) else th.muted;

        ui_gfx.drawCardElevated(ctx.surf, c, th.radius_card, bg, th.border_strong, if (active) th.card_elevation else 1);
        const tw = c.w -| (if (lo.compact) @as(u16, 48) else 116);
        txt(ctx, Rect.init(c.x +| 18, c.y +| (if (lo.compact) @as(u16, 10) else 20), tw, 28), if (lo.compact) .caption else .body, m.label(), .left, fg, bg);
        if (c.h >= 60) {
            txt(ctx, Rect.init(c.x +| 18, c.y +| (if (lo.compact) @as(u16, 36) else 56), tw, 24), .caption, mode_subs[idx], .left, sub_c, bg);
        }
        if (active and c.w > 110) {
            const csz: u16 = if (lo.compact) 20 else 32;
            ui_gfx.drawIcon(ctx.surf, .check, c.right() -| csz -| 16, c.y +| (c.h -| csz) / 2, csz, fg, bg);
        } else if (m == .desktop and desktop_locked and c.w > 220) {
            pill(ctx, Rect.init(c.right() -| 122, c.y +| (c.h -| 30) / 2, 104, 30), .caption, "LOCKED", false, th.danger, th.surface);
        }
    }

    if (!lo.amp_lockout.isEmpty()) {
        const lk = lo.amp_lockout;
        fillAreaTone(ctx, lk, 44);
        ui_gfx.strokeRoundedRect(ctx.surf, lk, th.radius_card, 3, th.danger);
        const pill_w: u16 = if (lo.compact) 96 else 136;
        pill(ctx, Rect.init(lk.x +| 12, lk.y +| (lk.h -| 30) / 2, pill_w, 30), .caption, "INTERLOCK", true, th.danger, th.accent_fg);
        txt(ctx, Rect.init(lk.x +| pill_w +| 24, lk.y +| 4, lk.w -| pill_w -| 36, lk.h -| 8), if (lo.compact) .caption else .body, app.out_ctrl.active_lockout.bannerText(), .left, th.ink, th.surface_alt);
    }

    if (!lo.amp_dac_card.isEmpty()) drawDacFilterCard(app, ctx, lo.amp_dac_card, lo.compact);
    if (!lo.amp_tel_card.isEmpty()) drawOutputTelemetryCard(app, ctx, lo.amp_tel_card, lo.compact);
}

noinline fn drawDacFilterCard(app: *const dap_app.DapApp, ctx: RenderCtx, card: Rect, compact: bool) void {
    const th = ctx.theme;
    const filt = app.dsp_state.dac_filter;
    const pad_x: u16 = if (compact) 14 else 24;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.border_strong, th.card_elevation);
    txt(ctx, Rect.init(card.x +| pad_x, card.y +| 12, card.w / 3, 30), .caption, "DIGITAL FILTER", .left, th.ink, th.bg);
    if (card.w > 640) {
        const thd_r = dacThdPillRect(card, compact);
        const thd_on = app.dsp_state.thd_comp.enabled;
        pill(ctx, thd_r, .caption, if (thd_on) "THD C2/C3: ON" else "THD C2/C3: OFF", thd_on, th.accent, if (thd_on) th.accent_fg else th.surface);
    }
    if (card.w > 460) {
        const pr = Rect.init(card.right() -| (pad_x +| 272), card.y +| 12, 272, 30);
        const rad = @min(th.radius_pill, pr.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, pr, rad, th.accent);
        txt(ctx, Rect.init(pr.x +| 12, pr.y, pr.w -| 34, pr.h), .caption, filt.label(), .center, th.accent_fg, th.accent);
        ui_gfx.drawChevron(ctx.surf, pr.right() -| 22, pr.y +| 9, 12, .right, th.accent_fg, th.accent);
    } else if (card.w > 260) {
        txt(ctx, Rect.init(card.x +| card.w / 2, card.y +| 12, card.w / 2 -| pad_x, 30), .caption, filt.label(), .right, th.ink_soft, th.bg);
    }

    const left_pad: u16 = if (compact) 48 else 72;
    const top_pad: u16 = if (compact) 42 else 54;
    const bot_pad: u16 = if (compact) 26 else 36;
    if (card.w <= left_pad + pad_x + 16 or card.h <= top_pad + bot_pad + 24) return;
    const plot = Rect.init(card.x +| left_pad, card.y +| top_pad, card.w -| left_pad -| pad_x, card.h -| top_pad -| bot_pad);

    ctx.surf.fillRect(plot, th.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, plot, 4, 1, th.border);
    txt(ctx, Rect.init(card.x +| 6, plot.y +| 2, left_pad -| 12, 18), .caption, "0 dB", .right, th.ink_soft, th.bg);
    txt(ctx, Rect.init(card.x +| 6, plot.y +| plot.h / 2 -| 9, left_pad -| 12, 18), .caption, "-60", .right, th.muted, th.bg);
    txt(ctx, Rect.init(card.x +| 6, plot.bottom() -| 18, left_pad -| 12, 18), .caption, "-120", .right, th.muted, th.bg);

    const curve_x = [_]u16{ 0, 38, 44, 48, 51, 54, 58, 66, 80, 100 };
    const curve_a = filt.rolloffAtten();
    const inner_y0: u16 = plot.y +| 4;
    const inner_h: u16 = plot.h -| 8;
    var px_arr: [curve_x.len]i32 = undefined;
    var py_arr: [curve_x.len]i32 = undefined;
    for (curve_x, 0..) |cx_p, i| {
        px_arr[i] = @intCast(plot.x +| (@as(u32, plot.w) * cx_p) / 100);
        py_arr[i] = @intCast(inner_y0 +| (@as(u32, inner_h) * curve_a[i]) / 100);
    }

    const bot_y: i32 = @intCast(plot.bottom() -| 1);
    for (0..curve_x.len - 1) |i| {
        const span = @max(px_arr[i + 1] - px_arr[i], 1);
        var sx: i32 = px_arr[i];
        while (sx < px_arr[i + 1]) : (sx += 2) {
            const cy = interpSmooth(py_arr[i], py_arr[i + 1], sx - px_arr[i], span);
            if (bot_y > cy and sx >= 0) {
                fillAreaTone(ctx, Rect.init(@intCast(sx), @intCast(@max(cy, 0)), 2, @intCast(bot_y - cy)), 76);
            }
        }
    }
    const nyq_x: u16 = plot.x +| plot.w / 2;
    var dy: u16 = plot.y +| 4;
    while (dy +| 4 < plot.bottom()) : (dy += 8) ctx.surf.vline(nyq_x, dy, 4, th.ink);

    for (0..curve_x.len - 1) |i| {
        ui_gfx.drawLineAA(ctx.surf, px_arr[i], py_arr[i], px_arr[i + 1], py_arr[i + 1], 3, th.accent, th.surface);
    }

    if (!compact and card.w >= 560) {
        const flbls = [_][]const u8{ "MP", "LA", "LF", "LR", "LS", "MF", "MS", "MD" };
        for (0..8) |fi| {
            const pr = dacFilterPresetPillRect(card, fi);
            if (pr.isEmpty()) continue;
            const active = (@backingInt(filt) == fi);
            pill(ctx, pr, .caption, flbls[fi], active, th.accent, if (active) th.accent_fg else th.surface);
        }
    } else {
        txt(ctx, Rect.init(plot.x, plot.bottom() +| 4, 72, 20), .caption, "0.0 Fs", .left, th.muted, th.bg);
        txt(ctx, Rect.init(nyq_x -| 64, plot.bottom() +| 4, 128, 20), .caption, "0.50 Fs NYQ", .center, th.ink, th.bg);
        txt(ctx, Rect.init(plot.right() -| 72, plot.bottom() +| 4, 72, 20), .caption, "1.0 Fs", .right, th.muted, th.bg);
    }
}

pub fn dacThdPillRect(card: Rect, compact: bool) Rect {
    if (compact or card.w <= 640 or card.h < 50) return .{};
    return Rect.init(card.right() -| (24 +| 272 +| 12 +| 156), card.y +| 12, 156, 30);
}

pub fn dacFilterPresetPillRect(card: Rect, idx: usize) Rect {
    if (idx >= 8 or card.w < 560 or card.h < 120) return .{};
    const strip = Rect.init(card.x +| 72, card.bottom() -| 30, card.w -| 96, 24);
    return strip.gridCell(8, 1, @intCast(idx), 0, 6, 0);
}

pub fn recorderMutePillRect(sc: Rect, compact: bool) Rect {
    if (sc.isEmpty() or sc.w < 360 or sc.h < 60) return .{};
    const w: u16 = if (compact) 116 else 160;
    const h: u16 = if (compact) 30 else 36;
    return Rect.init(sc.x +| 212, sc.y +| (sc.h -| (h +| 14)), w, h);
}

noinline fn drawTelemetryKvRow(ctx: RenderCtx, x: u16, y: u16, w: u16, label: []const u8, val: []const u8, val_fg: Color) void {
    const th = ctx.theme;
    txt(ctx, Rect.init(x, y, w / 2, 24), .caption, label, .left, th.muted, th.surface);
    txt(ctx, Rect.init(x +| w / 2, y, w -| w / 2, 24), .caption, val, .right, val_fg, th.surface);
}

fn formatDeciSigned(val: ?i16, unit: []const u8, empty: []const u8, buf: []u8) []const u8 {
    const v = val orelse return empty;
    var w = ui_gfx.fmt.SliceWriter.init(buf);
    if (v < 0) w.writeByte('-');
    w.writeDeciUnsigned(@abs(v));
    w.writeByte(' ');
    w.writeSlice(unit);
    return w.written();
}

noinline fn drawOutputTelemetryCard(app: *const dap_app.DapApp, ctx: RenderCtx, card: Rect, compact: bool) void {
    const th = ctx.theme;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    const pad: u16 = if (compact) 14 else 24;
    const inner_w = card.w -| (pad * 2);
    txt(ctx, Rect.init(card.x +| pad, card.y +| 12, inner_w / 2, 30), .caption, "OUTPUT & SIGNAL", .left, th.ink, th.surface);

    const is_analog = app.out_ctrl.route.isAnalog();
    const rail_pill = if (!is_analog) "Digital" else if (app.out_ctrl.amp_mode == .desktop) "+/-12V Desktop" else "+/-5.0V Portable";
    if (card.w > 340) pill(ctx, Rect.init(card.right() -| (pad +| 176), card.y +| 12, 176, 30), .caption, rail_pill, true, th.accent, th.accent_fg);
    ui_gfx.drawRule(ctx.surf, card.x +| pad, card.y +| 48, inner_w, th.border, false);

    const vol = app.dsp_state.volume;
    const vol_pm: u16 = if (vol.muted) 0 else @intCast((@as(u32, @min(vol.step, dap_dsp.VolumeControl.max_step)) * 1000) / dap_dsp.VolumeControl.max_step);
    var vbuf: [16]u8 = undefined;
    drawTelemetryKvRow(ctx, card.x +| pad, card.y +| 56, inner_w, "Volume Attenuation", vol.formatDb(&vbuf), th.ink);
    ui_gfx.drawProgressBar(ctx.surf, Rect.init(card.x +| pad, card.y +| 84, inner_w, 16), vol_pm, th.accent, th.bg, th.border_strong, false);

    const sig = app.out_ctrl.signal;
    var rms_b: [20]u8 = undefined;
    var sig_b: [56]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&sig_b);
    sw.writeSlice(formatDeciSigned(sig.rms_dbfs_dc, "dBFS", "-- dBFS", &rms_b));
    sw.writeSlice("  \xC2\xB7  SNR ");
    if (sig.measuredSnrDc()) |s| {
        sw.writeDeciUnsigned(s);
        sw.writeSlice(" dB");
    } else sw.writeSlice("--.- dB");

    var clk_b: [56]u8 = undefined;
    var clkw = ui_gfx.fmt.SliceWriter.init(&clk_b);
    clkw.writeSlice(if (sig.clock_locked) |lk| (if (lk) "PLL Locked" else "Unlocked") else "--");
    clkw.writeSlice("  \xC2\xB7  ");
    clkw.writeUint(sig.underrun_count);
    clkw.writeSlice(" UR / ");
    clkw.writeUint(sig.dc_fault_count);
    clkw.writeSlice(" DC");

    var bt_b: [56]u8 = undefined;
    const route_k: []const u8 = if (app.out_ctrl.route == .bluetooth) "BT Audio Link" else "Power Rail";
    const route_v: []const u8 = if (app.out_ctrl.route == .bluetooth) blk: {
        var bw = ui_gfx.fmt.SliceWriter.init(&bt_b);
        if (sig.bt_rssi_dbm) |r| {
            bw.writeInt(r);
            bw.writeSlice(" dBm");
        } else bw.writeSlice("-- dBm");
        bw.writeSlice(" \xC2\xB7 SNR ");
        if (sig.bt_snr_db) |s| {
            bw.writeUint(s);
            bw.writeSlice(" dB");
        } else bw.writeSlice("-- dB");
        if (sig.bt_bitrate_kbps) |br| {
            bw.writeSlice(" \xC2\xB7 ");
            bw.writeUint(br);
            bw.writeByte('k');
        }
        break :blk bw.written();
    } else (if (!is_analog) "Digital Output" else app.out_ctrl.amp_mode.label());

    var tb: [20]u8 = undefined;
    var pt_b: [48]u8 = undefined;
    var ptw = ui_gfx.fmt.SliceWriter.init(&pt_b);
    if (app.out_ctrl.env.pd_watts) |watts| {
        if (watts > 0) {
            ptw.writeUint(watts);
            ptw.writeSlice("W PD");
        } else if (app.out_ctrl.env.soc_pct) |soc| {
            ptw.writeUint(soc);
            ptw.writeByte('%');
            if (app.out_ctrl.env.avg_current_ma) |ma| {
                ptw.writeByte(' ');
                ptw.writeInt(ma);
                ptw.writeSlice("mA");
            }
        } else ptw.writeSlice("Battery");
    } else if (app.out_ctrl.env.soc_pct) |soc| {
        ptw.writeUint(soc);
        ptw.writeByte('%');
        if (app.out_ctrl.env.pack_mv) |mv| {
            ptw.writeByte(' ');
            ptw.writeDeciUnsigned(mv / 100);
            ptw.writeByte('V');
        }
    } else ptw.writeSlice("--");
    ptw.writeSlice("  \xC2\xB7  ");
    ptw.writeSlice(formatDeciSigned(app.out_ctrl.env.board_temp_dc, "C", "--.- C", &tb));

    const rows = [_]struct { k: []const u8, v: []const u8 }{
        .{ .k = "Signal / SNR", .v = sw.written() },
        .{ .k = "Clock / Faults", .v = clkw.written() },
        .{ .k = route_k, .v = route_v },
        .{ .k = "Power / Temp", .v = ptw.written() },
    };
    const row_step: u16 = if (compact) 28 else 36;
    var ry: u16 = card.y +| (if (compact) @as(u16, 108) else 116);
    for (rows) |row| {
        if (ry +| 24 >= card.bottom()) break;
        drawTelemetryKvRow(ctx, card.x +| pad, ry, inner_w, row.k, row.v, th.ink);
        ry +|= row_step;
    }
    if (app.out_ctrl.active_lockout != .none and ry +| 24 < card.bottom()) {
        drawTelemetryKvRow(ctx, card.x +| pad, ry, inner_w, "Lockout", app.out_ctrl.active_lockout.bannerText(), th.danger);
    }
}

pub noinline fn drawRecorder(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const attached = app.recorder.backend_attached;
    const has_live = attached and app.recorder.hasLiveSignal();
    const is_rec = attached and (app.recorder.state == .recording);
    const is_live_rec = is_rec and has_live;

    if (!lo.rec_status_card.isEmpty()) {
        const sc = lo.rec_status_card;
        ui_gfx.drawCardElevated(ctx.surf, sc, th.radius_card, th.surface, th.border_strong, th.card_elevation);
        txt(ctx, Rect.init(sc.x +| 20, sc.y +| 14, sc.w -| 210, 32), if (lo.compact) .body else .heading, app.recorder.source.label(), .left, th.ink, th.surface);

        const state_txt = if (!attached) "UNAVAILABLE" else if (app.recorder.muted) "[ X MIC MUTED ]" else switch (app.recorder.state) {
            .idle => "IDLE",
            .recording => "[ * MIC LIVE ]",
            .paused => "PAUSED",
            .saved => "SAVED",
        };
        const badge_r = Rect.init(sc.x +| 20, sc.y +| (sc.h -| 50), 184, 36);
        if (is_live_rec and !app.recorder.muted) {
            const rad = @min(th.radius_pill, badge_r.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, badge_r, rad, th.accent);
            ui_gfx.fillCircleAA(ctx.surf, @intCast(badge_r.x +| 20), @intCast(badge_r.y +| badge_r.h / 2), 5, th.accent_fg, th.accent);
            txt(ctx, Rect.init(badge_r.x +| 30, badge_r.y, badge_r.w -| 38, badge_r.h), .caption, state_txt, .center, th.accent_fg, th.accent);
        } else {
            pill(ctx, badge_r, .caption, state_txt, app.recorder.muted, if (app.recorder.muted) th.accent else th.border_strong, if (app.recorder.muted) th.accent_fg else th.bg);
        }
        const mute_r = recorderMutePillRect(sc, lo.compact);
        if (!mute_r.isEmpty()) {
            const m_lbl = if (app.recorder.muted) "UNMUTE MIC" else "MUTE MIC";
            pill(ctx, mute_r, .caption, m_lbl, app.recorder.muted, th.accent, if (app.recorder.muted) th.accent_fg else th.bg);
        }

        if (sc.w > 300) {
            var ebuf: [16]u8 = undefined;
            const elapsed_str = if (!attached)
                "--:--"
            else if (app.recorder.elapsed_ms > 0 and app.recorder.elapsed_ms < 1000)
                formatElapsed(app.recorder.elapsed_ms, app.recorder.elapsed_ms, &ebuf)
            else
                formatMmSs(app.recorder.elapsed_ms, &ebuf);
            txt(ctx, Rect.init(sc.right() -| 190, sc.y +| 12, 170, 42), if (lo.compact) .body else .display, elapsed_str, .right, if (attached) th.ink else th.muted, th.surface);
            var fbuf: [48]u8 = undefined;
            const status_sub = if (!attached) "Mic input not attached" else blk: {
                var fw = ui_gfx.fmt.SliceWriter.init(&fbuf);
                fw.writeSlice("WAV 48kHz/24-bit  \xC2\xB7  GAIN +");
                fw.writeUint(app.recorder.gain_db);
                fw.writeSlice(" dB");
                break :blk fw.written();
            };
            txt(ctx, Rect.init(sc.x +| 212, sc.y +| (sc.h -| 42), sc.w -| 232, 24), .caption, status_sub, .right, th.muted, th.surface);
        }
    }

    if (!lo.rec_vu_card.isEmpty()) {
        const vc = lo.rec_vu_card;
        ui_gfx.drawCardElevated(ctx.surf, vc, th.radius_card, th.bg, th.border_strong, th.card_elevation);
        const vu_hdr = if (app.recorder.clip_latched) "INPUT LEVEL [CLIP!]" else "INPUT LEVEL (dBFS)";
        txt(ctx, Rect.init(vc.x +| 20, vc.y +| 14, vc.w / 2, 24), .caption, vu_hdr, .left, if (app.recorder.clip_latched) th.danger else th.muted, th.bg);
        var pkbuf: [24]u8 = undefined;
        var pm: u16 = 0;
        var pk_s: []const u8 = "-- dBFS";
        const has_pk = attached and app.recorder.peak_dbfs_tenths != null;
        if (has_pk) {
            const clamped: i32 = std.math.clamp(app.recorder.peak_dbfs_tenths.?, -960, 0);
            pm = @intCast((@as(u32, @intCast(clamped + 960)) * 1000) / 960);
            var pkw = ui_gfx.fmt.SliceWriter.init(&pkbuf);
            if (clamped < 0) pkw.writeByte('-');
            pkw.writeDeciUnsigned(@abs(clamped));
            pkw.writeSlice(" dBFS");
            pk_s = pkw.written();
        }
        txt(ctx, Rect.init(vc.right() -| 190, vc.y +| 12, 170, 28), .body, pk_s, .right, if (has_pk) th.ink else th.muted, th.bg);

        const meter_r = Rect.init(vc.x +| 20, vc.y +| 54, vc.w -| 40, if (lo.compact) 30 else 42);
        fillAreaTone(ctx, meter_r, 32);
        ui_gfx.drawProgressBar(ctx.surf, meter_r, pm, th.accent, th.surface_alt, th.border_strong, false);
        const db_marks = [_][]const u8{ "-48", "-24", "-12", "-6", "0 dB" };
        for (db_marks, 0..) |mk, mi| {
            const mx = meter_r.x +| @as(u16, @intCast((@as(u32, meter_r.w -| 48) * mi) / 4));
            txt(ctx, Rect.init(mx, meter_r.bottom() +| 8, 48, 20), .caption, mk, if (mi == 0) .left else if (mi == 4) .right else .center, th.muted, th.bg);
        }
    }

    if (!lo.rec_btns[0].isEmpty()) {
        const br: FontRole = if (lo.compact) .caption else .body;
        const btn_fg = if (attached) th.border_strong else th.border;
        // RA8FW-2596: Match label strictly to recorder.state so RECORD never executes pause.
        const rec_lbl = if (is_rec) "PAUSE" else "RECORD";
        pill(ctx, lo.rec_btns[0], br, rec_lbl, attached, if (attached) th.accent else btn_fg, if (attached) th.accent_fg else th.bg);
        pill(ctx, lo.rec_btns[1], br, "STOP & SAVE", false, btn_fg, th.surface);
        pill(ctx, lo.rec_btns[2], br, app.recorder.source.label(), false, btn_fg, th.bg);
    }

    if (!lo.rec_wave_card.isEmpty()) drawRecorderWaveformCard(app, ctx, lo.rec_wave_card, lo.compact);
    if (!lo.rec_cfg_card.isEmpty()) drawRecorderConfigCard(app, ctx, lo);
    if (!lo.rec_clips_card.isEmpty()) drawRecorderClipsCard(app, ctx, lo.rec_clips_card, lo.compact);

    if (!lo.rec_footer.isEmpty()) {
        var cbuf: [64]u8 = undefined;
        const foot_s = if (!attached) "Mic input not attached" else blk: {
            var cw = ui_gfx.fmt.SliceWriter.init(&cbuf);
            cw.writeSlice("Saved Clips: ");
            cw.writeUint(app.recorder.saved_clips);
            cw.writeSlice("  \xC2\xB7  High-Pass Filter ");
            cw.writeSlice(if (app.recorder.hpf_enabled) "On" else "Off");
            break :blk cw.written();
        };
        txt(ctx, lo.rec_footer, .caption, foot_s, .center, th.muted, th.bg);
    }
}

noinline fn drawRecorderWaveformCard(app: *const dap_app.DapApp, ctx: RenderCtx, card: Rect, compact: bool) void {
    const th = ctx.theme;
    const pad: u16 = if (compact) 12 else 20;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.border_strong, 1);
    txt(ctx, Rect.init(card.x +| pad, card.y +| 10, card.w / 2, 22), .caption, "LEVEL HISTORY STRIP", .left, th.muted, th.bg);
    const right_lbl = if (app.recorder.peak_history_count > 0) "LIVE FRAMES" else "STANDBY";
    txt(ctx, Rect.init(card.x +| card.w / 2, card.y +| 10, card.w / 2 -| pad, 22), .caption, right_lbl, .right, th.ink_soft, th.bg);

    const top_off: u16 = if (compact) 36 else 42;
    const bot_off: u16 = if (compact) 12 else 18;
    if (card.h <= top_off + bot_off + 20 or card.w <= pad * 2 + 32) return;
    const plot = Rect.init(card.x +| pad, card.y +| top_off, card.w -| pad * 2, card.h -| top_off -| bot_off);
    ctx.surf.fillRect(plot, th.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, plot, 6, 1, th.border);

    // Reference dBFS horizontal dashed rules (-24 / -48 / -72 dBFS)
    for ([_]u16{ 1, 2, 3 }) |q| {
        const gy = plot.y +| (plot.h * q) / 4;
        var gx: u16 = plot.x +| 8;
        while (gx +| 6 < plot.right() -| 8) : (gx += 12) ctx.surf.hline(gx, gy, 5, th.border);
    }

    const hist_n = app.recorder.peak_history_count;
    if (hist_n == 0) {
        const mid_y = plot.y +| plot.h / 2;
        ctx.surf.hline(plot.x +| 16, mid_y, plot.w -| 32, th.muted);
        const msg = "Waiting for live mic signal";
        const msg_w = ui_gfx.measureText(ctx.font(.caption), msg);
        const pill_w = @min(msg_w +| 32, plot.w -| 32);
        const pill_h: u16 = @min(@as(u16, 30), plot.h -| 4);
        const pill_r = Rect.init(plot.x +| (plot.w -| pill_w) / 2, mid_y -| (pill_h / 2), pill_w, pill_h);
        ui_gfx.fillRoundedRect(ctx.surf, pill_r, pill_h / 2, th.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, pill_r, pill_h / 2, 1, th.border);
        txt(ctx, pill_r.insetXY(12, 0), .caption, msg, .center, th.muted, th.bg);
        return;
    }

    const slots: usize = dap_out.MicRecorderStub.history_len;
    const inner_w: u16 = plot.w -| 16;
    const step_w: u16 = @max(inner_w / @as(u16, @intCast(slots)), 3);
    const bar_w: u16 = @max(step_w -| 4, 2);
    const base_x: u16 = plot.x +| (plot.w -| step_w *| @as(u16, @intCast(slots))) / 2;
    const start_slot: usize = slots - hist_n;
    for (0..hist_n) |i| {
        const sample = app.recorder.historySampleAt(i) orelse continue;
        const clamped: i32 = std.math.clamp(sample, -960, 0);
        const norm_h: u16 = @intCast((@as(u32, @intCast(clamped + 960)) * (plot.h -| 12)) / 960);
        const bh: u16 = @max(norm_h, 4);
        const bx: u16 = base_x +| @as(u16, @intCast(start_slot + i)) *| step_w +| (step_w -| bar_w) / 2;
        const by: u16 = plot.bottom() -| 6 -| bh;
        const col = if (i + 6 >= hist_n) th.accent else th.ink_soft;
        ui_gfx.fillRoundedRect(ctx.surf, Rect.init(bx, by, bar_w, bh), 2, col);
    }
}

noinline fn drawRecorderConfigCard(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const card = lo.rec_cfg_card;
    const pad: u16 = if (lo.compact) 12 else 20;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.surface, th.border_strong, 1);
    txt(ctx, Rect.init(card.x +| pad, card.y +| 10, card.w / 2, 22), .caption, "INPUT GAIN & FILTER", .left, th.muted, th.surface);
    txt(ctx, Rect.init(card.x +| card.w / 2, card.y +| 10, card.w / 2 -| pad, 22), .caption, "48 kHz / 24-bit WAV", .right, th.ink_soft, th.surface);
    if (!lo.compact) {
        ui_gfx.drawRule(ctx.surf, card.x +| pad, card.y +| 40, card.w -| pad * 2, th.border, false);
        txt(ctx, Rect.init(card.x +| pad, card.y +| 48, (card.w -| pad * 3) / 2, 20), .caption, "MIC PREAMP GAIN", .left, th.muted, th.surface);
        txt(ctx, Rect.init(card.x +| pad * 2 +| (card.w -| pad * 3) / 2, card.y +| 48, (card.w -| pad * 3) / 2, 20), .caption, "HIGH-PASS FILTER", .left, th.muted, th.surface);
    }
    if (!lo.rec_gain_minus.isEmpty() and !lo.rec_gain_plus.isEmpty()) {
        const br: FontRole = if (lo.compact) .caption else .body;
        pill(ctx, lo.rec_gain_minus, br, "-3 dB", false, th.border_strong, th.bg);
        pill(ctx, lo.rec_gain_plus, br, "+3 dB", false, th.border_strong, th.bg);
        if (lo.rec_gain_plus.x > lo.rec_gain_minus.right() +| 8) {
            var gbuf: [16]u8 = undefined;
            var gw = ui_gfx.fmt.SliceWriter.init(&gbuf);
            gw.writeByte('+');
            gw.writeUint(app.recorder.gain_db);
            gw.writeSlice(" dB");
            const gr = Rect.init(lo.rec_gain_minus.right() +| 4, lo.rec_gain_minus.y, lo.rec_gain_plus.x -| lo.rec_gain_minus.right() -| 8, lo.rec_gain_minus.h);
            txt(ctx, gr, if (lo.compact) .caption else .body, gw.written(), .center, th.ink, th.surface);
        }
    }
    if (!lo.rec_hpf_toggle.isEmpty()) {
        const on = app.recorder.hpf_enabled;
        const lbl = if (on) "80 Hz HPF: ON" else "80 Hz HPF: OFF";
        pill(ctx, lo.rec_hpf_toggle, if (lo.compact) .caption else .body, lbl, on, th.accent, if (on) th.accent_fg else th.bg);
    }
}

noinline fn drawRecorderClipsCard(app: *const dap_app.DapApp, ctx: RenderCtx, card: Rect, compact: bool) void {
    const th = ctx.theme;
    const pad: u16 = if (compact) 12 else 20;
    const inner_w = card.w -| pad * 2;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.border_strong, 1);
    txt(ctx, Rect.init(card.x +| pad, card.y +| 12, inner_w / 2, 24), .caption, "SAVED CLIPS", .left, th.ink, th.bg);
    var cnt_buf: [24]u8 = undefined;
    var cw = ui_gfx.fmt.SliceWriter.init(&cnt_buf);
    cw.writeUint(app.recorder.saved_clips);
    cw.writeSlice(if (app.recorder.saved_clips == 1) " CLIP" else " CLIPS");
    txt(ctx, Rect.init(card.x +| pad +| inner_w / 2, card.y +| 12, inner_w -| inner_w / 2, 24), .caption, cw.written(), .right, th.muted, th.bg);
    ui_gfx.drawRule(ctx.surf, card.x +| pad, card.y +| 42, inner_w, th.border, false);

    if (card.h < 88) return;
    if (app.recorder.saved_clips == 0) {
        const body_r = Rect.init(card.x +| pad, card.y +| 50, inner_w, card.h -| 58);
        const cy = body_r.y +| (body_r.h -| (if (compact) @as(u16, 24) else 54)) / 2;
        txt(ctx, Rect.init(body_r.x, cy, body_r.w, 26), if (compact) .caption else .body, "No clips saved this session", .center, th.ink_soft, th.bg);
        if (!compact and cy +| 54 <= body_r.bottom()) {
            txt(ctx, Rect.init(body_r.x, cy +| 30, body_r.w, 22), .caption, "Press RECORD, then STOP & SAVE to log a clip", .center, th.muted, th.bg);
        }
        return;
    }

    var nbuf: [48]u8 = undefined;
    var nw = ui_gfx.fmt.SliceWriter.init(&nbuf);
    nw.writeSlice("REC_");
    var tmp: [12]u8 = undefined;
    var v: u64 = app.recorder.saved_clips;
    var idx: usize = tmp.len;
    while (v > 0) : (v /= 10) {
        idx -= 1;
        tmp[idx] = @intCast('0' + (v % 10));
    }
    const digits = tmp.len - idx;
    var p: usize = digits;
    while (p < 4) : (p += 1) nw.writeByte('0');
    nw.writeSlice(tmp[idx..]);
    nw.writeSlice(".WAV");

    var dbuf: [16]u8 = undefined;
    const dur_s = formatMmSs(app.recorder.last_clip_ms, &dbuf);
    var sbuf: [64]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&sbuf);
    sw.writeSlice(app.recorder.source.label());
    sw.writeSlice("  \xC2\xB7  48 kHz / 24-bit");

    const row_r = Rect.init(card.x +| pad, card.y +| 56, inner_w, if (compact) 46 else 64);
    ui_gfx.drawCardElevated(ctx.surf, row_r, 10, th.surface, th.border, 1);
    txt(ctx, Rect.init(row_r.x +| 16, row_r.y +| 8, row_r.w -| 110, 26), if (compact) .caption else .body, nw.written(), .left, th.ink, th.surface);
    txt(ctx, Rect.init(row_r.right() -| 96, row_r.y +| 8, 80, 26), .caption, dur_s, .right, th.ink, th.surface);
    if (!compact) {
        txt(ctx, Rect.init(row_r.x +| 16, row_r.y +| 36, row_r.w -| 32, 20), .caption, sw.written(), .left, th.muted, th.surface);
    }
}

pub noinline fn drawLibraryPager(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout, total_items: usize) void {
    const per_page = lo.libraryRowsPerPage();
    if (total_items <= per_page) return;
    const th = ctx.theme;
    const off = app.currentLibOffset();
    const cur_page: usize = (off / per_page) + 1;
    const total_pages: usize = (total_items + per_page - 1) / per_page;
    const has_prev = off > 0;
    const has_next = off + per_page < total_items;

    if (!lo.lib_pager_prev.isEmpty()) {
        pill(ctx, lo.lib_pager_prev, .caption, "< PREV", false, if (has_prev) th.ink else th.border, th.bg);
    }
    if (!lo.lib_pager_label.isEmpty()) {
        var buf: [32]u8 = undefined;
        var w = ui_gfx.fmt.SliceWriter.init(&buf);
        w.writeSlice("PAGE ");
        w.writeUint(cur_page);
        w.writeSlice(" / ");
        w.writeUint(total_pages);
        txt(ctx, lo.lib_pager_label, .caption, w.written(), .center, th.muted, th.bg);
    }
    if (!lo.lib_pager_next.isEmpty()) {
        pill(ctx, lo.lib_pager_next, .caption, "NEXT >", false, if (has_next) th.ink else th.border, th.bg);
    }
    if (!lo.lib_scrollbar.isEmpty() and total_items > 0) {
        const sb = lo.lib_scrollbar;
        ctx.surf.fillRect(sb, th.track);
        const thumb_h: u16 = @max(@as(u16, 28), @as(u16, @intCast((@as(u32, sb.h) * per_page) / total_items)));
        const max_off = total_items -| per_page;
        const thumb_y: u16 = if (max_off > 0)
            sb.y +| @as(u16, @intCast((@as(u32, sb.h -| thumb_h) * @min(off, max_off)) / max_off))
        else
            sb.y;
        ctx.surf.fillRect(Rect.init(sb.x, thumb_y, sb.w, @min(thumb_h, sb.bottom() -| thumb_y)), th.accent);
    }
}

pub noinline fn drawLibraryDrillHeader(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    if (!app.lib_nav.isDrilled() or lo.lib_drill_bar.isEmpty()) return;
    const th = ctx.theme;
    const bar = lo.lib_drill_bar;
    ui_gfx.fillRoundedRect(ctx.surf, bar, 10, th.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, bar, 10, 1, th.border_strong);
    pill(ctx, lo.lib_drill_back, .caption, "< BACK", false, th.ink, th.bg);
    pill(ctx, lo.lib_drill_play_all, .caption, "PLAY ALL", true, th.accent, th.accent_fg);
    const tx = lo.lib_drill_back.right() +| 12;
    const tw = lo.lib_drill_play_all.x -| tx -| 12;
    if (tw > 24) {
        var bbuf: [144]u8 = undefined;
        const crumb = app.lib_nav.formatBreadcrumb(&bbuf);
        txt(ctx, Rect.init(tx, bar.y, tw, bar.h), .caption, crumb, .left, th.ink, th.surface);
    }
}

pub noinline fn drawLibraryAzRail(ctx: RenderCtx, lo: *const dap_layout.Layout, total_items: usize) void {
    const rail = lo.lib_az_rail;
    if (rail.isEmpty() or total_items < 2) return;
    const th = ctx.theme;
    const letters = lib_nav_mod.az_letters;
    const cell_h: u16 = @max(rail.h / @as(u16, @intCast(letters.len)), 12);
    ui_gfx.fillRoundedRect(ctx.surf, rail, 6, th.surface);
    for (letters, 0..) |ch, i| {
        const cy: u16 = rail.y +| @as(u16, @intCast(i)) * cell_h;
        if (cy + cell_h > rail.bottom()) break;
        const s_ch = [_]u8{ch};
        txt(ctx, Rect.init(rail.x, cy, rail.w, cell_h), .caption, &s_ch, .center, th.muted, th.surface);
    }
}

pub fn formatTrackLoadError(err: dap_app.TrackLoadError) []const u8 {
    return switch (err) {
        error.LoaderUnavailable => "Audio loader unavailable",
        error.SdNotMounted => "SD card not mounted",
        error.TrackNotFound => "Track file not found on SD",
        error.UnsupportedFormat => "Unsupported audio format",
        error.BufferTooSmall => "Track too large for decode buffer",
        error.IoFailed => "SD read error while loading track",
    };
}

pub noinline fn drawTrackErrorBanner(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const err = app.track_load_error orelse return;
    const b = lo.err_banner;
    if (b.isEmpty()) return;
    const th = ctx.theme;
    ui_gfx.drawCardElevated(ctx.surf, b, th.radius_card, th.bg, th.danger, th.card_elevation);
    ui_gfx.strokeRoundedRect(ctx.surf, b, th.radius_card, 3, th.danger);
    const badge = Rect.init(b.x +| 12, b.y +| 14, 72, 26);
    pill(ctx, badge, .caption, "ERROR", true, th.danger, th.accent_fg);
    const text_x = badge.right() +| 10;
    const right_edge = if (app.nextQueuedTrackId() != null) lo.err_skip_btn.x else lo.err_dismiss_btn.x;
    const text_w = right_edge -| text_x -| 10;
    if (text_w > 40) {
        txt(ctx, Rect.init(text_x, b.y +| 10, text_w, 34), .body, formatTrackLoadError(err), .left, th.ink, th.bg);
        const fname = app.trackLoadErrorTitle();
        const sub = if (fname.len > 0) fname else "Check file format or SD card";
        txt(ctx, Rect.init(text_x, b.y +| 48, text_w, 28), .caption, sub, .left, th.muted, th.bg);
    }
    if (app.nextQueuedTrackId() != null) {
        pill(ctx, lo.err_skip_btn, .caption, "SKIP NEXT", true, th.accent, th.accent_fg);
    }
    pill(ctx, lo.err_dismiss_btn, .caption, "DISMISS", false, th.border_strong, th.bg);
}

pub noinline fn drawTrackModal(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const tr = app.modalTrack();
    if (app.track_modal == .action_sheet) {
        if (lo.track_sheet_card.isEmpty()) return;
        dap_render.drawModalScrim(ctx.surf, lo.track_sheet_card);
        ui_gfx.drawCardElevated(ctx.surf, lo.track_sheet_card, th.radius_card, th.bg, th.border_strong, 3);
        ui_gfx.strokeRoundedRect(ctx.surf, lo.track_sheet_card, th.radius_card, 3, th.border_strong);
        txt(ctx, lo.track_sheet_title, .body, if (tr) |t| t.title() else "Track Actions", .center, th.ink, th.bg);
        var sbuf: [96]u8 = undefined;
        const sub = if (tr) |t| dap_render.formatTrackSubtitle(t, &sbuf) else "";
        txt(ctx, lo.track_sheet_subtitle, .caption, sub, .center, th.muted, th.bg);
        const labels = [4][]const u8{ "Play Now", "Play Next", "Add to Queue", "Track Info" };
        for (lo.track_sheet_btns, 0..) |br, i| pill(ctx, br, .body, labels[i], i == 0, th.accent, if (i == 0) th.accent_fg else th.surface);
        if (lo.track_sheet_cancel_rule_y > 0 and lo.track_sheet_card.w > 56) {
            ui_gfx.drawRule(ctx.surf, lo.track_sheet_card.x +| 28, lo.track_sheet_cancel_rule_y, lo.track_sheet_card.w -| 56, th.border, false);
        }
        pill(ctx, lo.track_sheet_cancel, .body, "Cancel", false, th.border_strong, th.bg);
        return;
    }
    if (lo.track_info_card.isEmpty()) return;
    dap_render.drawModalScrim(ctx.surf, lo.track_info_card);
    ui_gfx.drawCardElevated(ctx.surf, lo.track_info_card, th.radius_card, th.bg, th.border_strong, 3);
    ui_gfx.strokeRoundedRect(ctx.surf, lo.track_info_card, th.radius_card, 3, th.border_strong);
    txt(ctx, lo.track_info_title, .heading, "Track Info", .center, th.ink, th.bg);
    if (tr) |t| {
        var bbuf: [44]u8 = undefined;
        var dbuf: [20]u8 = undefined;
        var abuf: [96]u8 = undefined;
        const rows = [5][]const u8{
            t.title(),
            dap_render.formatTrackSubtitle(t, &abuf),
            dap_render.formatHiResBadge(t, &bbuf),
            dap_render.formatDurationOrDash(t.duration_ms, &dbuf),
            t.folder(),
        };
        for (lo.track_info_rows, 0..) |rr, i| txt(ctx, rr, .caption, rows[i], .left, if (i == 0) th.ink else th.muted, th.bg);
    }
    pill(ctx, lo.track_info_close, .body, "Close", true, th.accent, th.accent_fg);
}

pub noinline fn drawSafetyConfirmModal(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const card = lo.safety_modal_card;
    if (card.isEmpty()) return;
    const th = ctx.theme;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.danger, th.card_elevation);
    const is_hv = (app.safety_modal == .confirm_desktop_hv);
    const title = if (is_hv) "ENABLE DESKTOP +/-12V?" else "ENABLE FIXED LINE OUT?";
    const body1 = if (is_hv)
        "High-voltage balanced stage for hard-to-drive headphones."
    else
        "Locks DAC output to 0.0 dBFS full-scale line level.";
    const body2 = if (is_hv)
        "Disconnect sensitive IEMs before confirming."
    else
        "Disconnect ALL headphones/IEMs before confirming!";
    const pad: u16 = if (lo.compact) 16 else 24;
    txt(ctx, Rect.init(card.x +| pad, card.y +| 20, card.w -| pad * 2, 34), .body, title, .center, th.danger, th.bg);
    txt(ctx, Rect.init(card.x +| pad, card.y +| 70, card.w -| pad * 2, 28), .caption, body1, .center, th.ink, th.bg);
    txt(ctx, Rect.init(card.x +| pad, card.y +| 104, card.w -| pad * 2, 28), .caption, body2, .center, th.muted, th.bg);
    pill(ctx, lo.safety_modal_cancel, .body, "CANCEL", false, th.border_strong, th.bg);
    pill(ctx, lo.safety_modal_confirm, .body, "CONFIRM", true, th.danger, th.accent_fg);
}

test "render_panels drawOutputAmp renders analog, lockout, and bluetooth telemetry cleanly across viewports" {
    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 1072, .h = 1344 },
        .{ .w = 480, .h = 760 },
    };
    const fb_buf_len = (1072 * 1344) / 2;
    const fb = try std.testing.allocator.alloc(u8, fb_buf_len);
    defer std.testing.allocator.free(fb);

    for (viewports) |vp| {
        const used = (@as(usize, vp.w) * vp.h) / 2;
        var surf = ui_gfx.Surface.init(vp.w, vp.h, fb[0..used], .gray4);
        const rctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

        var app = dap_app.DapApp.init();
        app.out_ctrl.env.se_jack_inserted = true;
        app.out_ctrl.env.pd_watts = 45;
        app.out_ctrl.env.board_temp_dc = 362;
        app.out_ctrl.signal.rms_dbfs_dc = -185;
        app.out_ctrl.signal.noise_floor_dbfs_dc = -1095;
        app.out_ctrl.signal.clock_locked = true;

        surf.clear(rctx.theme.bg);
        const lo_normal = dap_layout.Layout.compute(vp.w, vp.h, false);
        drawOutputAmp(&app, rctx, &lo_normal);
        const crc_se = surf.crc32();
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

        // Lockout banner changes rendered output cleanly without OOB writes.
        app.out_ctrl.active_lockout = .se_headphone_hv_blocked;
        surf.clear(rctx.theme.bg);
        const lo_lock = dap_layout.Layout.compute(vp.w, vp.h, true);
        drawOutputAmp(&app, rctx, &lo_lock);
        try std.testing.expect(surf.crc32() != crc_se);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

        // Bluetooth route renders BLE RSSI/SNR/bitrate telemetry path.
        app.out_ctrl.route = .bluetooth;
        app.out_ctrl.active_lockout = .none;
        app.out_ctrl.signal.bt_rssi_dbm = -54;
        app.out_ctrl.signal.bt_snr_db = 31;
        app.out_ctrl.signal.bt_bitrate_kbps = 990;
        surf.clear(rctx.theme.bg);
        drawOutputAmp(&app, rctx, &lo_normal);
        try std.testing.expect(surf.crc32() != crc_se);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}

test "render_panels drawRecorder covers unattached, live history, and saved clips across viewports" {
    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 1072, .h = 1344 },
        .{ .w = 480, .h = 760 },
    };
    const fb_buf_len = (1072 * 1344) / 2;
    const fb = try std.testing.allocator.alloc(u8, fb_buf_len);
    defer std.testing.allocator.free(fb);

    for (viewports) |vp| {
        const used = (@as(usize, vp.w) * vp.h) / 2;
        var surf = ui_gfx.Surface.init(vp.w, vp.h, fb[0..used], .gray4);
        const rctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };
        const lo = dap_layout.Layout.compute(vp.w, vp.h, false);

        var app = dap_app.DapApp.init();
        surf.clear(rctx.theme.bg);
        drawRecorder(&app, rctx, &lo);
        const crc_unattached = surf.crc32();
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

        // Live recording state with peak history bars and saved clip entry.
        app.recorder.attachBackend(true);
        app.recorder.start();
        app.recorder.elapsed_ms = 650;
        app.recorder.peak_dbfs_tenths = -124;
        app.recorder.peak_history[0] = -420;
        app.recorder.peak_history[1] = -240;
        app.recorder.peak_history[2] = -124;
        app.recorder.peak_history_count = 3;
        app.recorder.saved_clips = 2;
        app.recorder.last_clip_ms = 12_345;
        surf.clear(rctx.theme.bg);
        drawRecorder(&app, rctx, &lo);
        try std.testing.expect(surf.crc32() != crc_unattached);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}
