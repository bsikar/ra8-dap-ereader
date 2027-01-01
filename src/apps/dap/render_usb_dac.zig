//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Dedicated Desktop USB-DAC UI screen (`Screen.usb_dac`), 0 mW static GC16 Desk
//! Placard + auto-dim screensaver (`RA8FW-2328`), and 0 mW E-Ink Now Playing standby
//! sleep screen (`RA8FW-2371`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dap_app = @import("app.zig");
const dap_layout = @import("layout.zig");
const dap_render = @import("render.zig");

const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;
const txt = dap_render.txt;
const pill = dap_render.pill;

/// Desk Screen-Saver controller (`RA8FW-2328`):
/// - Fades frontlight after `30 s` idle (`dim_after_ms`)
/// - Renders one clean static `GC16` Desk Placard at `60 s` (`placard_after_ms`) and
///   marks `epd_powered_down = true` (`0 mW / 0 EMI` with `TPS651851` off)
/// - Wakes immediately on touch, volume change, sample-rate change, or hardware alert.
pub const DeskScreensaverState = struct {
    pub const dim_after_ms: u32 = 30_000;
    pub const placard_after_ms: u32 = 60_000;

    idle_ms: u32 = 0,
    frontlight_dimmed: bool = false,
    placard_active: bool = false,
    epd_powered_down: bool = false,
    placard_render_pending: bool = false,

    pub fn wake(self: *DeskScreensaverState) bool {
        const was_asleep = self.frontlight_dimmed or self.placard_active or self.epd_powered_down;
        self.idle_ms = 0;
        self.frontlight_dimmed = false;
        self.placard_active = false;
        self.epd_powered_down = false;
        self.placard_render_pending = false;
        return was_asleep;
    }

    /// Advance idle timer in Desk USB-DAC mode. Returns true on state transition.
    pub fn tick(self: *DeskScreensaverState, dt_ms: u32) bool {
        self.idle_ms +|= dt_ms;
        var changed = false;
        if (!self.frontlight_dimmed and self.idle_ms >= dim_after_ms) {
            self.frontlight_dimmed = true;
            changed = true;
        }
        if (!self.placard_active and self.idle_ms >= placard_after_ms) {
            self.placard_active = true;
            self.placard_render_pending = true;
            self.epd_powered_down = true;
            changed = true;
        }
        return changed;
    }
};

pub const UsbDacRects = struct {
    hero_card: Rect = .{},
    profile_pill: Rect = .{},
    sidetone_pill: Rect = .{},
    port_pill: Rect = .{},
    meters_pill: Rect = .{},
    vol_down: Rect = .{},
    vol_mute: Rect = .{},
    vol_up: Rect = .{},
    status_card: Rect = .{},
};

pub fn computeUsbDacRects(lo: *const dap_layout.Layout) UsbDacRects {
    var r: UsbDacRects = .{};
    const body = lo.body;
    if (body.isEmpty()) return r;
    const pad: u16 = if (lo.compact) 14 else 28;
    const inner = body.insetXY(pad, 14);
    const hero_h: u16 = if (lo.compact) 140 else 210;
    r.hero_card = Rect.init(inner.x, inner.y, inner.w, @min(hero_h, inner.h / 2));

    const ctrl_y = r.hero_card.bottom() +| 14;
    const ctrl_h: u16 = if (lo.compact) 42 else 52;
    const row1 = Rect.init(inner.x, ctrl_y, inner.w, ctrl_h);
    r.profile_pill = row1.gridCell(2, 1, 0, 0, 12, 0);
    r.sidetone_pill = row1.gridCell(2, 1, 1, 0, 12, 0);

    const row2 = Rect.init(inner.x, row1.bottom() +| 10, inner.w, ctrl_h);
    r.port_pill = row2.gridCell(2, 1, 0, 0, 12, 0);
    r.meters_pill = row2.gridCell(2, 1, 1, 0, 12, 0);

    const row3 = Rect.init(inner.x, row2.bottom() +| 12, inner.w, ctrl_h);
    r.vol_down = row3.gridCell(3, 1, 0, 0, 10, 0);
    r.vol_mute = row3.gridCell(3, 1, 1, 0, 10, 0);
    r.vol_up = row3.gridCell(3, 1, 2, 0, 10, 0);

    const st_y = row3.bottom() +| 14;
    if (inner.bottom() > st_y + 60) {
        r.status_card = Rect.init(inner.x, st_y, inner.w, inner.bottom() -| st_y);
    }
    return r;
}

pub noinline fn drawUsbDacScreen(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const r = computeUsbDacRects(lo);
    if (r.hero_card.isEmpty()) return;

    // 1. Hero UAC2 Format / Clock Lock / Volume Card
    const hc = r.hero_card;
    ui_gfx.drawCardElevated(ctx.surf, hc, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    txt(ctx, Rect.init(hc.x +| 20, hc.y +| 14, hc.w -| 40, 24), .caption, "DESKTOP USB-DAC (XMOS XU316 UAC2)", .left, th.muted, th.surface);

    var fmt_buf: [64]u8 = undefined;
    var fw = ui_gfx.fmt.SliceWriter.init(&fmt_buf);
    if (app.out_ctrl.xu316_playback_rate_hz > 0) {
        fw.writeSlice(app.out_ctrl.xu316FormatLabel());
        fw.writeSlice(" ");
        fw.writeUint(app.out_ctrl.xu316_playback_rate_hz / 1000);
        fw.writeSlice(" kHz");
    } else {
        fw.writeSlice("Waiting for USB Host");
    }
    txt(ctx, Rect.init(hc.x +| 20, hc.y +| 44, hc.w -| 210, 44), if (lo.compact) .heading else .display, fw.written(), .left, th.ink, th.surface);

    var vbuf: [16]u8 = undefined;
    const vol_str = if (app.dsp_state.volume.muted) "MUTED" else app.dsp_state.volume.formatDb(&vbuf);
    txt(ctx, Rect.init(hc.right() -| 185, hc.y +| 44, 165, 44), if (lo.compact) .heading else .display, vol_str, .right, th.ink, th.surface);

    var clk_buf: [96]u8 = undefined;
    var cw = ui_gfx.fmt.SliceWriter.init(&clk_buf);
    cw.writeSlice(if (app.out_ctrl.signal.clock_locked == true) "Clock: LOCKED (" else "Clock: UNLOCKED (");
    if (app.out_ctrl.xu316_fb_ppm >= 0) cw.writeByte('+');
    cw.writeInt(app.out_ctrl.xu316_fb_ppm);
    cw.writeSlice(" ppm)  |  Capture: ");
    if (app.out_ctrl.uac2_profile == .audiophile_exclusive or app.out_ctrl.xu316_capture_rate_hz == 0) {
        cw.writeSlice("OFF (ADC Hi-Z)");
    } else {
        cw.writeUint(app.out_ctrl.xu316_capture_rate_hz / 1000);
        cw.writeSlice(" kHz");
    }
    txt(ctx, Rect.init(hc.x +| 20, hc.bottom() -| 42, hc.w -| 40, 26), .caption, cw.written(), .left, th.ink_soft, th.surface);

    // 2. Control Pills (UAC2 Profile, Digital Sidetone, Data Port, Desk Meters)
    var prof_buf: [48]u8 = undefined;
    var pw = ui_gfx.fmt.SliceWriter.init(&prof_buf);
    pw.writeSlice("Profile: ");
    pw.writeSlice(app.out_ctrl.uac2_profile.shortLabel());
    pill(ctx, r.profile_pill, .caption, pw.written(), app.out_ctrl.uac2_profile == .audiophile_exclusive, th.accent, if (app.out_ctrl.uac2_profile == .audiophile_exclusive) th.accent_fg else th.bg);

    var st_buf: [40]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&st_buf);
    sw.writeSlice("Sidetone: ");
    sw.writeSlice(app.out_ctrl.sidetone_level.shortLabel());
    const st_on = app.out_ctrl.sidetone_level != .off;
    pill(ctx, r.sidetone_pill, .caption, sw.written(), st_on, th.accent, if (st_on) th.accent_fg else th.bg);

    var dp_buf: [40]u8 = undefined;
    var dw = ui_gfx.fmt.SliceWriter.init(&dp_buf);
    dw.writeSlice("Data Port: ");
    dw.writeSlice(app.out_ctrl.usb_data_port_pref.label());
    pill(ctx, r.port_pill, .caption, dw.written(), false, th.border_strong, th.bg);

    pill(ctx, r.meters_pill, .caption, if (app.out_ctrl.desk_meters_enabled) "Meters: 1 Hz ON" else "Meters: OFF (0 EMI)", app.out_ctrl.desk_meters_enabled, th.border_strong, if (app.out_ctrl.desk_meters_enabled) th.accent_fg else th.bg);

    // 3. Unified 0.5 dB Volume Row
    pill(ctx, r.vol_down, .body, "- 0.5 dB", false, th.border_strong, th.bg);
    pill(ctx, r.vol_mute, .body, if (app.dsp_state.volume.muted) "UNMUTE" else "MUTE", app.dsp_state.volume.muted, th.accent, if (app.dsp_state.volume.muted) th.accent_fg else th.bg);
    pill(ctx, r.vol_up, .body, "+ 0.5 dB", false, th.border_strong, th.bg);

    // 4. Power / Rail / Thermal / Bypass Status Card
    if (!r.status_card.isEmpty()) {
        const sc = r.status_card;
        ui_gfx.drawCardElevated(ctx.surf, sc, th.radius_card, th.bg, th.border, 1);
        const pad_x: u16 = 20;
        const w = sc.w -| 40;
        var ry: u16 = sc.y +| 16;
        const step: u16 = if (lo.compact) 28 else 36;

        const rail_s = if (app.out_ctrl.amp_mode == .desktop) "4.4mm Balanced - Desktop +/-12V" else if (app.out_ctrl.effectiveAnalogRoute() == .bal_4_4mm) "4.4mm Balanced - Portable +/-5V" else "3.5mm Headphones - Portable +/-5V";
        drawKv(ctx, sc.x +| pad_x, ry, w, "Output / Rail", rail_s);
        ry +|= step;

        var pd_buf: [48]u8 = undefined;
        var pdw = ui_gfx.fmt.SliceWriter.init(&pd_buf);
        if (app.out_ctrl.env.pd_watts) |watts| {
            if (watts >= 20) {
                pdw.writeUint(watts);
                pdw.writeSlice("W USB-C PD (Desk Ready)");
            } else if (app.out_ctrl.env.usb_host_attached or watts > 0) {
                pdw.writeSlice("USB 5V (Non-PD - Portable Only)");
            } else {
                pdw.writeSlice("Battery");
            }
        } else if (app.out_ctrl.env.usb_host_attached) {
            pdw.writeSlice("USB 5V (Non-PD - Portable Only)");
        } else {
            pdw.writeSlice("Battery");
        }
        drawKv(ctx, sc.x +| pad_x, ry, w, "USB-PD / Power", pdw.written());
        ry +|= step;

        var tmp_buf: [32]u8 = undefined;
        var tw = ui_gfx.fmt.SliceWriter.init(&tmp_buf);
        if (app.out_ctrl.env.board_temp_dc) |t| {
            if (t < 0) tw.writeByte('-');
            tw.writeDeciUnsigned(@abs(t));
            tw.writeSlice(" C");
        } else {
            tw.writeSlice("--.- C");
        }
        if (ry +| 24 < sc.bottom()) {
            drawKv(ctx, sc.x +| pad_x, ry, w, "Amp Temp", tw.written());
        }
    }
}

/// Static 0 mW GC16 Desk DAC Placard rendered at 60 s idle before powering down TPS651851.
pub noinline fn drawDeskPlacard(app: *const dap_app.DapApp, ctx: RenderCtx) void {
    const th = ctx.theme;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    ctx.surf.fill(th.bg);
    const card = Rect.init(48, 80, w -| 96, h -| 160);
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.surface, th.border_strong, 2);
    txt(ctx, Rect.init(card.x +| 24, card.y +| 40, card.w -| 48, 28), .caption, "USB-DAC STANDBY PLACARD (0 mW E-INK)", .center, th.muted, th.surface);

    var fbuf: [64]u8 = undefined;
    var fw = ui_gfx.fmt.SliceWriter.init(&fbuf);
    fw.writeSlice(app.out_ctrl.xu316FormatLabel());
    if (app.out_ctrl.xu316_playback_rate_hz > 0) {
        fw.writeSlice(" ");
        fw.writeUint(app.out_ctrl.xu316_playback_rate_hz / 1000);
        fw.writeSlice(" kHz");
    }
    txt(ctx, Rect.init(card.x +| 24, card.y +| (card.h / 3), card.w -| 48, 52), .display, fw.written(), .center, th.ink, th.surface);

    var vbuf: [16]u8 = undefined;
    txt(ctx, Rect.init(card.x +| 24, card.y +| (card.h / 2), card.w -| 48, 44), .heading, app.dsp_state.volume.formatDb(&vbuf), .center, th.ink, th.surface);
    txt(ctx, Rect.init(card.x +| 24, card.bottom() -| 64, card.w -| 48, 28), .caption, "Touch or adjust volume to wake display", .center, th.muted, th.surface);
}

/// Crisp 0 mW E-Ink Now Playing standby screen (`RA8FW-2371`).
pub noinline fn drawNowPlayingSleepScreen(app: *const dap_app.DapApp, ctx: RenderCtx) void {
    const th = ctx.theme;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    ctx.surf.fill(th.bg);

    const art_sz: u16 = @min(w -| 160, h / 2);
    const art_r = Rect.init((w -| art_sz) / 2, 72, art_sz, art_sz);
    ui_gfx.drawCardElevated(ctx.surf, art_r, th.radius_card, th.surface, th.border_strong, 2);
    const cx: i32 = @intCast(art_r.x +| art_r.w / 2);
    const cy: i32 = @intCast(art_r.y +| art_r.h / 2);
    const rad: i32 = @intCast(@max(art_sz / 3, 24));
    ui_gfx.strokeCircleAA(ctx.surf, cx, cy, rad, 3, th.ink, th.surface);
    ui_gfx.strokeCircleAA(ctx.surf, cx, cy, @divTrunc(rad, 3), 2, th.muted, th.surface);

    var y = art_r.bottom() +| 36;
    const tr_title = if (app.currentTrack()) |tr| tr.title() else "Music Standby";
    const tr_artist = if (app.currentTrack()) |tr| tr.artist() else "RA8 Audio Player";
    txt(ctx, Rect.init(48, y, w -| 96, 44), .display, tr_title, .center, th.ink, th.bg);
    y +|= 50;
    txt(ctx, Rect.init(48, y, w -| 96, 32), .heading, tr_artist, .center, th.muted, th.bg);
    y +|= 48;

    var info_buf: [96]u8 = undefined;
    var iw = ui_gfx.fmt.SliceWriter.init(&info_buf);
    if (app.currentTrack()) |tr| {
        iw.writeSlice(tr.codec.label());
        iw.writeSlice(" ");
        iw.writeUint(tr.bit_depth);
        iw.writeByte('/');
        iw.writeUint(tr.sample_rate_hz / 1000);
        iw.writeSlice("k  |  ");
    }
    iw.writeSlice(app.out_ctrl.route.label());
    iw.writeSlice("  |  ");
    var vbuf: [16]u8 = undefined;
    iw.writeSlice(app.dsp_state.volume.formatDb(&vbuf));
    txt(ctx, Rect.init(36, y, w -| 72, 28), .body, iw.written(), .center, th.ink_soft, th.bg);

    txt(ctx, Rect.init(36, h -| 56, w -| 72, 24), .caption, "NOW PLAYING  |  E-INK STANDBY", .center, th.muted, th.bg);
}

fn drawKv(ctx: RenderCtx, x: u16, y: u16, w: u16, k: []const u8, v: []const u8) void {
    const th = ctx.theme;
    const kw = (w * 2) / 5;
    txt(ctx, Rect.init(x, y, kw, 24), .caption, k, .left, th.muted, th.bg);
    txt(ctx, Rect.init(x +| kw, y, w -| kw, 24), .caption, v, .right, th.ink, th.bg);
}

test "DeskScreensaverState dims frontlight at 30s and activates 0mW placard at 60s" {
    var ss: DeskScreensaverState = .{};
    try std.testing.expect(!ss.tick(29_000));
    try std.testing.expect(!ss.frontlight_dimmed);
    try std.testing.expect(ss.tick(1_000));
    try std.testing.expect(ss.frontlight_dimmed);
    try std.testing.expect(!ss.placard_active);
    try std.testing.expect(ss.tick(30_000));
    try std.testing.expect(ss.placard_active);
    try std.testing.expect(ss.epd_powered_down);
    try std.testing.expect(ss.wake());
    try std.testing.expect(!ss.placard_active);
    try std.testing.expect(!ss.epd_powered_down);
}
