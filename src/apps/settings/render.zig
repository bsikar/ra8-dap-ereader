//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete display-agnostic Dieter Rams / Braun Settings renderer powered by
//! `ui_gfx.RenderCtx`, baked 4-bit AA Liberation 2 fonts, semantic `Theme`
//! tokens (`epaper_light`, `epaper_dark`, `oled_color`), and single-source
//! `layout.Layout` geometry (zero `anytype`, zero raw `u4`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_app = @import("app.zig");
const device = @import("device.zig");
const layout = @import("layout.zig");

const Rect = ui_gfx.Rect;
const Color = ui_gfx.Color;
const RenderCtx = ui_gfx.RenderCtx;
const Layout = layout.Layout;

const menu_sections = [_]settings_app.Section{
    .wifi, .bluetooth, .display, .power, .storage, .thermal, .ota, .about, .factory_reset,
};
const waveform_prefs = [_]device.RefreshPreference{ .quality_gc16, .balanced_gc4, .fast_du, .ultra_a2 };

const BufFmt = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn str(self: *BufFmt, s: []const u8) void {
        const n = @min(s.len, self.buf.len - self.len);
        @memcpy(self.buf[self.len..][0..n], s[0..n]);
        self.len += n;
    }

    fn u32Dec(self: *BufFmt, val: u32) void {
        var tmp: [10]u8 = undefined;
        var v = val;
        var i: usize = tmp.len;
        if (v == 0) {
            self.str("0");
            return;
        }
        while (v > 0) : (v /= 10) {
            i -= 1;
            tmp[i] = @intCast('0' + (v % 10));
        }
        self.str(tmp[i..]);
    }

    fn i32Dec(self: *BufFmt, val: i32) void {
        if (val < 0) self.str("-");
        self.u32Dec(@intCast(@abs(val)));
    }

    fn dec2(self: *BufFmt, val: u32) void {
        if (val < 10) self.str("0");
        self.u32Dec(val);
    }

    fn slice(self: *const BufFmt) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const RenderStats = struct {
    section: settings_app.Section,
    dark_mode: bool,
};

pub const Renderer = struct {
    pub const draw = renderDraw;
};

pub const draw = renderDraw;

fn renderDraw(app: *const settings_app.SettingsApp, ctx: RenderCtx) RenderStats {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    const lo = Layout.compute(w, h);
    ctx.surf.clear(ctx.theme.bg);
    if (w == 0 or h == 0) return .{ .section = app.section, .dark_mode = ctx.theme.is_dark };

    drawHeader(app, ctx, &lo);
    switch (app.section) {
        .root_menu => drawRootMenu(app, ctx, &lo),
        .wifi => drawWifi(app, ctx, &lo),
        .bluetooth => drawBluetooth(app, ctx, &lo),
        .display => drawDisplay(app, ctx, &lo),
        .power => drawPower(app, ctx, &lo),
        .storage => drawStorage(app, ctx, &lo),
        .thermal => drawThermal(app, ctx, &lo),
        .ota => drawOta(app, ctx, &lo),
        .about => drawAbout(app, ctx, &lo),
        .factory_reset => drawFactoryReset(app, ctx, &lo),
    }
    return .{ .section = app.section, .dark_mode = ctx.theme.is_dark };
}

fn txt(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, s: []const u8, al: ui_gfx.TextAlign, fg: Color, bg: Color) void {
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(role), r, s, al, fg, bg);
}

fn drawPillBtn(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, text: []const u8, filled: bool, bg_surface: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const rad = @min(ctx.theme.radius_pill, r.h / 2);
    const fill_c = if (filled) ctx.theme.accent else bg_surface;
    const fg_c = if (filled) ctx.theme.accent_fg else ctx.theme.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, ctx.theme.border_strong);
    txt(ctx, r.insetXY(8, 0), role, text, .center, fg_c, fill_c);
}

fn ditherTone(ctx: RenderCtx, level: enum { soft, mid, strong }) u8 {
    return if (ctx.theme.is_dark) switch (level) {
        .soft => 44,
        .mid => 104,
        .strong => 184,
    } else switch (level) {
        .soft => 228,
        .mid => 168,
        .strong => 76,
    };
}

fn drawTelemetryBar(ctx: RenderCtx, r: Rect, permille: u16, dither_fill: bool, marker_pm: ?u16) void {
    if (r.w < 12 or r.h < 8) return;
    const rad = r.h / 2;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, ctx.theme.track);
    const iw = r.w -| 2;
    const clamped: u16 = @min(permille, 1000);
    const fw: u16 = @intCast((@as(u32, iw) * clamped) / 1000);
    if (fw > 0 and r.h > 2) {
        const fill_r = Rect.init(r.x +| 1, r.y +| 1, fw, r.h -| 2);
        if (dither_fill and !ctx.theme.profile.supports_color) {
            ui_gfx.fillRoundedRectDither(ctx.surf, fill_r, fill_r.h / 2, ditherTone(ctx, .strong));
        } else {
            const fill_c = if (dither_fill) Color.blend4(ctx.theme.accent, ctx.theme.track, 11) else ctx.theme.accent;
            ui_gfx.fillRoundedRect(ctx.surf, fill_r, fill_r.h / 2, fill_c);
        }
    }
    ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, ctx.theme.border_strong);
    if (marker_pm) |mp| {
        const mx: u16 = r.x +| 1 +| @as(u16, @intCast((@as(u32, iw) * @min(mp, 1000)) / 1000));
        ctx.surf.fillRect(Rect.init(mx, r.y +| 2, 2, r.h -| 4), if (clamped >= mp) ctx.theme.accent_fg else ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(mx, r.bottom(), 2, 5), ctx.theme.muted);
    }
}

fn sectionIndex(sec: settings_app.Section) usize {
    for (menu_sections, 0..) |m, idx| if (m == sec) return idx + 1;
    return 0;
}

fn sectionIcon(sec: settings_app.Section) ui_gfx.IconKind {
    return switch (sec) {
        .wifi => .wifi,
        .bluetooth => .bluetooth,
        .display => .display,
        .power => .battery,
        .storage => .storage,
        .thermal => .thermal,
        .ota => .ota,
        .about => .info,
        .factory_reset => .reset,
        .root_menu => .settings,
    };
}

fn sectionValue(app: *const settings_app.SettingsApp, sec: settings_app.Section, bf: *BufFmt) []const u8 {
    bf.len = 0;
    return switch (sec) {
        .wifi => if (app.wifi.state == .connected and app.wifi.connectedSsid().len > 0)
            app.wifi.connectedSsid()
        else if (app.wifi.enabled) "On" else "Off",
        .bluetooth => if (app.bt.connectedDevice()) |dev|
            dev.name()
        else if (app.bt.enabled) app.bt.active_codec.label() else "Off",
        .display => blk: {
            bf.str(app.display.refresh_pref.label());
            bf.str(" \xC2\xB7 ");
            bf.str(if (app.display.dark_mode) "Dark" else "Light");
            break :blk bf.slice();
        },
        .power => blk: {
            bf.u32Dec(@min(app.power.soc_pct, 100));
            bf.str("% \xC2\xB7 ");
            if (app.power.pd_watts > 0) {
                bf.u32Dec(app.power.pd_voltage.volts());
                bf.str("V PD");
            } else {
                bf.str(app.power.charge_state.label());
            }
            break :blk bf.slice();
        },
        .storage => if (app.storage.sd_mounted) blk: {
            bf.u32Dec(app.storage.sdFreeMib() / 1024);
            bf.str(" GiB free");
            break :blk bf.slice();
        } else "SD Ejected",
        .thermal => blk: {
            var tbuf: [16]u8 = undefined;
            bf.str(device.ThermalTelemetry.formatTempC(app.thermal.peakTempDc(), &tbuf));
            bf.str(" \xC2\xB7 ");
            bf.str(app.thermal.tier.label());
            break :blk bf.slice();
        },
        .ota => if (app.ota.state == .up_to_date) "Up to date" else "Check",
        .about => app.about.firmware_ver,
        .factory_reset => "Reset",
        .root_menu => "",
    };
}

fn drawHeader(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    ctx.surf.fillRect(lo.header, th.surface);
    ui_gfx.drawRule(ctx.surf, 0, lo.header.bottom() -| 1, lo.header.w, th.border_strong, false);
    const title_role: ui_gfx.FontRole = if (lo.compact) .body else .heading;

    if (app.section != .root_menu) {
        if (!lo.header_back.isEmpty()) {
            const br = lo.header_back;
            const rad = @min(th.radius_pill, br.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, br, rad, th.bg);
            ui_gfx.strokeRoundedRect(ctx.surf, br, rad, 2, th.border_strong);
            ui_gfx.drawIcon(ctx.surf, .back, br.x +| 10, br.y +| 10, 24, th.ink, th.bg);
            txt(ctx, Rect.init(br.x +| 36, br.y, br.w -| 44, br.h), .body, "BACK", .center, th.ink, th.bg);
        }
        txt(ctx, lo.header_sub_title, title_role, app.section.title(), .left, th.ink, th.surface);
        if (!lo.header_sec_pill.isEmpty()) {
            var bf: BufFmt = .{};
            bf.str("SEC ");
            bf.dec2(@intCast(sectionIndex(app.section)));
            drawPillBtn(ctx, lo.header_sec_pill, .caption, bf.slice(), false, th.surface);
        }
    } else {
        ui_gfx.drawIcon(ctx.surf, .settings, 26, 20, 28, th.ink, th.surface);
        txt(ctx, lo.header_root_title, title_role, app.section.title(), .left, th.ink, th.surface);
        if (!lo.header_mode_pill.isEmpty()) {
            const mp = lo.header_mode_pill;
            const rad = @min(th.radius_pill, mp.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, mp, rad, th.bg);
            ui_gfx.strokeRoundedRect(ctx.surf, mp, rad, 2, th.border_strong);
            ui_gfx.drawIcon(ctx.surf, if (th.is_dark) .moon else .sun, mp.x +| 10, mp.y +| 6, 24, th.ink, th.bg);
            const lbl = if (th.profile.supports_color) "OLED COLOR" else if (th.is_dark) "DARK MODE" else "E-PAPER";
            txt(ctx, Rect.init(mp.x +| 36, mp.y, mp.w -| 44, mp.h), .caption, lbl, .center, th.ink, th.bg);
        }
    }
}

fn drawRootMenu(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    for (menu_sections, 0..) |sec, i| {
        const r = lo.menu_rows[i];
        if (r.isEmpty()) continue;
        const sel = (i == app.menu_index);
        const row_bg = if (sel) th.surface else th.bg;
        ui_gfx.drawCardElevated(ctx.surf, r, th.radius_card, row_bg, if (sel) th.border_strong else th.border, if (sel) th.card_elevation else 1);
        if (sel and r.w > 64 and r.h > 24) {
            ui_gfx.fillRoundedRect(ctx.surf, Rect.init(r.x +| 6, r.y +| 14, 4, r.h -| 28), 2, th.accent);
        }

        const icon_sz: u16 = if (r.h >= 72) 30 else 24;
        const icon_y: u16 = r.y +| (r.h -| icon_sz) / 2;
        var cur_x: u16 = r.x +| 14;
        if (r.w >= 320) {
            var nbf: BufFmt = .{};
            nbf.dec2(@intCast(i + 1));
            txt(ctx, Rect.init(cur_x, r.y, 28, r.h), .caption, nbf.slice(), .center, th.muted, row_bg);
            cur_x = cur_x +| 36;
        }
        switch (sec) {
            .wifi => ui_gfx.drawWifiIcon(ctx.surf, cur_x, icon_y, icon_sz, if (app.wifi.enabled) 3 else 0, th.ink, row_bg),
            .power => ui_gfx.drawBatteryIcon(ctx.surf, cur_x, icon_y, icon_sz, @min(app.power.soc_pct, 100), app.power.charge_state.isCharging(), th.ink, row_bg),
            .display => ui_gfx.drawIcon(ctx.surf, if (app.display.dark_mode) .moon else .sun, cur_x, icon_y, icon_sz, th.ink, row_bg),
            else => ui_gfx.drawIcon(ctx.surf, sectionIcon(sec), cur_x, icon_y, icon_sz, th.ink, row_bg),
        }
        cur_x = cur_x +| icon_sz +| 14;

        const chev_x: u16 = r.right() -| 34;
        const show_val = r.w >= 420;
        const val_w: u16 = if (r.w >= 760) 320 else 150;
        const title_r: u16 = if (show_val) chev_x -| (val_w +| 16) else chev_x -| 10;
        txt(ctx, Rect.init(cur_x, r.y, title_r -| cur_x, r.h), .body, sec.title(), .left, th.ink, row_bg);
        if (show_val) {
            var vbf: BufFmt = .{};
            const val = sectionValue(app, sec, &vbf);
            if (val.len > 0) txt(ctx, Rect.init(chev_x -| (val_w +| 10), r.y, val_w, r.h), if (lo.compact) .caption else .body, val, .right, th.muted, row_bg);
        }
        if (r.w > 96) ui_gfx.drawChevron(ctx.surf, chev_x, r.y +| (r.h -| 16) / 2, 16, .right, if (sel) th.ink else th.muted, row_bg);
    }

    if (!lo.root_summary_card.isEmpty()) {
        const sr = lo.root_summary_card;
        ui_gfx.drawRule(ctx.surf, sr.x, lo.root_summary_label.y -| 12, sr.w, th.border, false);
        txt(ctx, lo.root_summary_label, .caption, "SYSTEM TELEMETRY SNAPSHOT", .left, th.muted, th.bg);
        ui_gfx.drawCardElevated(ctx.surf, sr, th.radius_card, th.surface, th.border, 1);

        const soc = @min(app.power.soc_pct, 100);
        var b0: BufFmt = .{};
        b0.u32Dec(soc);
        b0.str("%");
        var b1: BufFmt = .{};
        b1.u32Dec(app.power.pack_mv);
        b1.str(" mV \xC2\xB7 ");
        b1.u32Dec(app.power.pd_watts);
        b1.str("W");
        var b2: [16]u8 = undefined;
        const cells = [_]struct { lbl: []const u8, val: []const u8, sub: []const u8, kind: ui_gfx.IconKind }{
            .{ .lbl = "2S POWER", .val = b0.slice(), .sub = b1.slice(), .kind = .battery },
            .{ .lbl = "WAVEFORM", .val = app.display.refresh_pref.shortCode(), .sub = if (app.display.dark_mode) "Eclipse Dark" else "Paper Light", .kind = if (app.display.dark_mode) .moon else .sun },
            .{ .lbl = "PEAK TEMP", .val = device.ThermalTelemetry.formatTempC(app.thermal.peakTempDc(), &b2), .sub = app.thermal.tier.label(), .kind = .thermal },
            .{ .lbl = "FIRMWARE", .val = app.about.firmware_ver, .sub = if (app.about.active_slot == .bank_a) "Active Bank A" else "Active Bank B", .kind = .info },
        };
        for (cells, 0..) |cell, idx| {
            const cr = lo.root_summary_cells[idx];
            if (idx > 0) ctx.surf.vline(cr.x, cr.y +| 20, cr.h -| 40, th.border);
            if (idx == 0) {
                ui_gfx.drawBatteryIcon(ctx.surf, cr.x +| 16, cr.y +| 16, 26, soc, app.power.charge_state.isCharging(), th.ink, th.surface);
            } else {
                ui_gfx.drawIcon(ctx.surf, cell.kind, cr.x +| 16, cr.y +| 16, 26, th.ink, th.surface);
            }
            txt(ctx, Rect.init(cr.x +| 48, cr.y +| 16, cr.w -| 60, 26), .caption, cell.lbl, .left, th.muted, th.surface);
            txt(ctx, Rect.init(cr.x +| 16, cr.y +| 54, cr.w -| 32, 42), .heading, cell.val, .left, th.ink, th.surface);
            txt(ctx, Rect.init(cr.x +| 16, cr.y +| 104, cr.w -| 32, 26), .caption, cell.sub, .left, th.muted, th.surface);
        }
        if (lo.root_footer_rule_y > 0) {
            ui_gfx.drawRule(ctx.surf, sr.x, lo.root_footer_rule_y, sr.w, th.border, true);
            txt(ctx, lo.root_footer_left, .caption, "ED060KHE 1072x1448 \xC2\xB7 300 PPI \xC2\xB7 16-GRAY", .left, th.muted, th.bg);
            txt(ctx, lo.root_footer_right, .caption, "RA8P1 \xC2\xB7 2S LIPO \xC2\xB7 OCTAL NOR 64M", .right, th.muted, th.bg);
        }
    }
}

fn drawWifi(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const tc = lo.wifi_toggle_card;
    ui_gfx.drawCardElevated(ctx.surf, tc, th.radius_card, th.surface, th.border, 1);
    ui_gfx.drawWifiIcon(ctx.surf, tc.x +| 16, tc.y +| 18, 32, if (app.wifi.enabled) 3 else 0, th.ink, th.surface);
    txt(ctx, Rect.init(tc.x +| 60, tc.y, tc.w -| 180, tc.h), .body, "Wi-Fi Radio (ESP32-C6)", .left, th.ink, th.surface);
    if (!lo.wifi_toggle.isEmpty()) ui_gfx.drawToggle(ctx.surf, lo.wifi_toggle.x, lo.wifi_toggle.y, app.wifi.enabled, th.accent, th.surface);

    const sc = lo.wifi_status_card;
    ui_gfx.drawCardElevated(ctx.surf, sc, th.radius_card, th.bg, th.border, 0);
    const st_lbl = switch (app.wifi.state) {
        .off => "RADIO OFF",
        .disconnected => "DISCONNECTED",
        .scanning => "SCANNING...",
        .connecting => "CONNECTING...",
        .connected => "CONNECTED",
        .auth_failed => "AUTH FAILED",
    };
    drawPillBtn(ctx, Rect.init(sc.x +| 14, sc.y +| 12, @min(176, sc.w -| 28), 32), .caption, st_lbl, app.wifi.state == .connected, th.bg);
    if (app.wifi.state == .connected and sc.w > 420) {
        var ibf: BufFmt = .{};
        ibf.str(app.wifi.connectedSsid());
        ibf.str(" \xC2\xB7 ");
        ibf.str(app.wifi.ipv4());
        txt(ctx, Rect.init(sc.x +| 202, sc.y, sc.w -| 218, sc.h), .body, ibf.slice(), .right, th.muted, th.bg);
    }
    ui_gfx.drawRule(ctx.surf, sc.x, sc.bottom() +| 12, sc.w, th.border, false);

    var i: usize = 0;
    while (i < app.wifi.ap_count) : (i += 1) {
        const rr = lo.wifiApRow(i);
        if (rr.isEmpty()) break;
        const ap = &app.wifi.aps[i];
        const sel = (i == app.wifi.selected_index);
        const row_bg = if (sel) th.surface else th.bg;
        ui_gfx.drawCardElevated(ctx.surf, rr, th.radius_card, row_bg, if (sel) th.border_strong else th.border, if (sel) th.card_elevation else 1);
        ui_gfx.drawWifiIcon(ctx.surf, rr.x +| 16, rr.y +| 18, 32, @min(ap.signalBars(), 3), th.ink, row_bg);
        const pill_w: u16 = if (rr.w > 340) 136 else 0;
        const txt_w = rr.w -| (76 +| pill_w);
        txt(ctx, Rect.init(rr.x +| 60, rr.y +| 6, txt_w, 32), .body, ap.ssid(), .left, th.ink, row_bg);
        var rbf: BufFmt = .{};
        rbf.str("CH ");
        rbf.u32Dec(ap.channel);
        rbf.str(" \xC2\xB7 ");
        rbf.i32Dec(ap.rssi_dbm);
        rbf.str(" dBm");
        if (ap.saved) rbf.str(" \xC2\xB7 Saved");
        txt(ctx, Rect.init(rr.x +| 60, rr.y +| 38, txt_w, 24), .caption, rbf.slice(), .left, th.muted, row_bg);
        if (pill_w > 0) drawPillBtn(ctx, Rect.init(rr.right() -| (pill_w +| 14), rr.y +| 18, pill_w, 32), .caption, ap.security.label(), sel, row_bg);
    }
}

fn drawBluetooth(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const tc = lo.bt_toggle_card;
    ui_gfx.drawCardElevated(ctx.surf, tc, th.radius_card, th.surface, th.border, 1);
    ui_gfx.drawIcon(ctx.surf, .bluetooth, tc.x +| 16, tc.y +| 18, 32, th.ink, th.surface);
    txt(ctx, Rect.init(tc.x +| 60, tc.y, tc.w -| 180, tc.h), .body, "Bluetooth Audio (LDAC / aptX)", .left, th.ink, th.surface);
    if (!lo.bt_toggle.isEmpty()) ui_gfx.drawToggle(ctx.surf, lo.bt_toggle.x, lo.bt_toggle.y, app.bt.enabled, th.accent, th.surface);

    var i: usize = 0;
    while (i < app.bt.device_count) : (i += 1) {
        const rr = lo.btDeviceRow(i);
        if (rr.isEmpty()) break;
        const dev = &app.bt.devices[i];
        const conn = (dev.state == .connected);
        const row_bg = if (conn) th.surface else th.bg;
        ui_gfx.drawCardElevated(ctx.surf, rr, th.radius_card, row_bg, if (conn) th.border_strong else th.border, if (conn) th.card_elevation else 1);
        ui_gfx.drawIcon(ctx.surf, .bluetooth, rr.x +| 16, rr.y +| 22, 30, th.ink, row_bg);
        const pill_w: u16 = if (rr.w > 340) 156 else 0;
        const txt_w = rr.w -| (76 +| pill_w);
        txt(ctx, Rect.init(rr.x +| 58, rr.y +| 8, txt_w, 32), .body, dev.name(), .left, th.ink, row_bg);
        var cbf: BufFmt = .{};
        cbf.str(dev.preferred_codec.label());
        if (dev.battery_pct) |bp| {
            cbf.str(" \xC2\xB7 Battery ");
            cbf.u32Dec(@min(bp, 100));
            cbf.str("%");
        }
        txt(ctx, Rect.init(rr.x +| 58, rr.y +| 42, txt_w, 24), .caption, cbf.slice(), .left, th.muted, row_bg);
        if (pill_w > 0) {
            const st_lbl = switch (dev.state) {
                .connected => "CONNECTED",
                .pairing => "PAIRING...",
                .paired => "PAIRED",
                .discovered => "DISCOVERED",
            };
            drawPillBtn(ctx, Rect.init(rr.right() -| (pill_w +| 14), rr.y +| 19, pill_w, 36), .caption, st_lbl, conn, row_bg);
        }
    }
}

fn drawWaveformSwatchPreview(ctx: RenderCtx, r: Rect, pref: device.RefreshPreference) void {
    if (r.w < 16 or r.h < 16) return;
    const th = ctx.theme;
    switch (pref) {
        .quality_gc16 => ui_gfx.drawGradientBand(ctx.surf, r, if (th.is_dark) 244 else 16, if (th.is_dark) 16 else 244, false),
        .balanced_gc4 => {
            const tones = [_]Color{
                th.ink,
                Color.blend4(th.ink, th.bg, 10),
                Color.blend4(th.ink, th.bg, 5),
                th.bg,
            };
            const seg_w: u16 = @max(r.w / 4, 1);
            for (tones, 0..) |tone, idx| {
                const sx = r.x +| @as(u16, @intCast(idx)) *| seg_w;
                ctx.surf.fillRect(Rect.init(sx, r.y, if (idx == 3) r.right() -| sx else seg_w, r.h), tone);
            }
        },
        .fast_du => {
            ctx.surf.fillRect(r, th.bg);
            const cw: u16 = @max(r.w / 6, 1);
            var ci: u16 = 0;
            while (ci < 6) : (ci += 1) {
                const sx = r.x +| ci *| cw;
                const sw = if (ci == 5) r.right() -| sx else cw;
                if ((ci % 3) == 0) {
                    ctx.surf.fillRect(Rect.init(sx, r.y, sw, r.h), th.ink);
                } else if ((ci % 3) == 1) {
                    ui_gfx.fillRectDither(ctx.surf, Rect.init(sx, r.y, sw, r.h), ditherTone(ctx, .mid));
                }
            }
        },
        .ultra_a2 => {
            const cw: u16 = @max(r.w / 8, 1);
            const rh: u16 = @max(r.h / 3, 1);
            var ry: u16 = 0;
            while (ry < 3) : (ry += 1) {
                var cx: u16 = 0;
                while (cx < 8) : (cx += 1) {
                    const sx = r.x +| cx *| cw;
                    const sy = r.y +| ry *| rh;
                    const cell_r = Rect.init(sx, sy, if (cx == 7) r.right() -| sx else cw, if (ry == 2) r.bottom() -| sy else rh);
                    ctx.surf.fillRect(cell_r, if (((cx + ry) & 1) == 0) th.ink else th.bg);
                }
            }
        },
    }
    ui_gfx.strokeRoundedRect(ctx.surf, r, 6, 1, th.border_strong);
}

fn drawDisplay(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const fl = lo.disp_fl_card;
    ui_gfx.drawCardElevated(ctx.surf, fl, th.radius_card, th.surface, th.border, 1);

    const warm = @min(app.display.frontlight_warm_pct, 100);
    var wbf: BufFmt = .{};
    wbf.u32Dec(warm);
    wbf.str("%");
    const ws = lo.disp_warm_slider;
    ui_gfx.drawIcon(ctx.surf, .sun, ws.x, 92, 28, th.ink, th.surface);
    txt(ctx, Rect.init(ws.x +| 38, 90, ws.w -| 130, 32), .body, "Warm Frontlight", .left, th.ink, th.surface);
    txt(ctx, Rect.init(ws.right() -| 90, 90, 90, 32), .body, wbf.slice(), .right, th.ink, th.surface);
    ui_gfx.drawSlider(ctx.surf, ws, warm, th.accent, th.surface, th.track);

    ui_gfx.drawRule(ctx.surf, ws.x, 178, ws.w, th.border, false);

    const cool = @min(app.display.frontlight_cool_pct, 100);
    var cbf: BufFmt = .{};
    cbf.u32Dec(cool);
    cbf.str("%");
    const cs = lo.disp_cool_slider;
    ui_gfx.drawIcon(ctx.surf, .moon, cs.x, 192, 28, th.ink, th.surface);
    txt(ctx, Rect.init(cs.x +| 38, 190, cs.w -| 130, 32), .body, "Cool Frontlight", .left, th.ink, th.surface);
    txt(ctx, Rect.init(cs.right() -| 90, 190, 90, 32), .body, cbf.slice(), .right, th.ink, th.surface);
    ui_gfx.drawSlider(ctx.surf, cs, cool, th.accent, th.surface, th.track);

    // Refresh Waveform cycle row
    const rr = lo.disp_refresh_row;
    ui_gfx.drawIcon(ctx.surf, .sliders, rr.x, rr.y +| 10, 28, th.ink, th.bg);
    const ref_lbl_w = if (!lo.disp_refresh_pill.isEmpty()) lo.disp_refresh_pill.x -| (rr.x +| 46) else rr.w -| 40;
    txt(ctx, Rect.init(rr.x +| 38, rr.y, ref_lbl_w, rr.h), .body, "Refresh Waveform", .left, th.ink, th.bg);
    if (!lo.disp_refresh_pill.isEmpty()) drawPillBtn(ctx, lo.disp_refresh_pill, .body, app.display.refresh_pref.label(), true, th.bg);

    // Eclipse Dark Mode row
    const dr = lo.disp_dark_row;
    ui_gfx.drawIcon(ctx.surf, .moon, dr.x, dr.y +| 8, 28, th.ink, th.bg);
    txt(ctx, Rect.init(dr.x +| 38, dr.y, dr.w -| 160, dr.h), .body, "Eclipse Dark Mode", .left, th.ink, th.bg);
    if (!lo.disp_dark_toggle.isEmpty()) ui_gfx.drawToggle(ctx.surf, lo.disp_dark_toggle.x, lo.disp_dark_toggle.y, app.display.dark_mode, th.accent, th.bg);

    // 4 Tactile Bayer-Dithered Waveform Swatch Cards
    if (!lo.disp_swatches[0].isEmpty()) {
        ui_gfx.drawRule(ctx.surf, lo.disp_swatch_label.x, lo.disp_swatch_label.y -| 8, lo.disp_swatch_label.w, th.border, false);
        txt(ctx, lo.disp_swatch_label, .caption, "WAVEFORM SWATCHES  \xC2\xB7  TAP TO APPLY", .left, th.muted, th.bg);
        for (waveform_prefs, 0..) |pref, idx| {
            const sw = lo.disp_swatches[idx];
            if (sw.isEmpty()) continue;
            const active = (app.display.refresh_pref == pref);
            const card_bg = if (active) th.surface else th.bg;
            ui_gfx.drawCardElevated(ctx.surf, sw, th.radius_card, card_bg, if (active) th.border_strong else th.border, if (active) @min(th.card_elevation +| 1, 3) else 1);
            if (active) ui_gfx.strokeRoundedRect(ctx.surf, sw.inset(1), th.radius_card -| 1, 2, th.accent);

            const prev_h: u16 = if (sw.h >= 200) 84 else @max(sw.h * 38 / 100, 32);
            const prev_r = Rect.init(sw.x +| 12, sw.y +| 12, sw.w -| 24, prev_h);
            drawWaveformSwatchPreview(ctx, prev_r, pref);
            const lbl_y = prev_r.bottom() +| 10;
            txt(ctx, Rect.init(sw.x +| 12, lbl_y, sw.w -| 24, 30), .body, pref.label(), .left, th.ink, card_bg);
            if (sw.h >= 148) txt(ctx, Rect.init(sw.x +| 12, lbl_y +| 32, sw.w -| 24, 22), .caption, pref.subtitle(), .left, th.muted, card_bg);
            if (sw.h >= 190) {
                const foot_y = sw.bottom() -| 42;
                if (active) {
                    drawPillBtn(ctx, Rect.init(sw.x +| 12, foot_y, @min(sw.w -| 44, 108), 28), .caption, "ACTIVE", true, card_bg);
                    if (sw.w >= 160) ui_gfx.drawIcon(ctx.surf, .check, sw.right() -| 36, foot_y +| 3, 22, th.accent, card_bg);
                } else {
                    ui_gfx.drawRule(ctx.surf, sw.x +| 14, foot_y +| 14, sw.w -| 28, th.border, false);
                }
            }
        }
    }

    // Panel Specification Card
    if (!lo.disp_spec_card.isEmpty()) {
        const sp = lo.disp_spec_card;
        const inner = sp.insetXY(24, 20);
        const hw = inner.w / 2;
        ui_gfx.drawCardElevated(ctx.surf, sp, th.radius_card, th.surface, th.border, th.card_elevation);
        txt(ctx, Rect.init(inner.x, inner.y, inner.w, 22), .caption, "E-PAPER PANEL SPECIFICATION", .left, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x, inner.y +| 24, inner.w, 38), .heading, "ED060KHE \xC2\xB7 Carta 1300 (300 PPI)", .left, th.ink, th.surface);
        ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 68, inner.w, th.border, false);

        txt(ctx, Rect.init(inner.x, inner.y +| 82, hw, 30), .body, "Panel Geometry", .left, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x +| hw, inner.y +| 82, hw, 30), .body, "1072 x 1448 \xC2\xB7 16-Gray", .right, th.ink, th.surface);

        var gbf: BufFmt = .{};
        gbf.str("Every ");
        gbf.u32Dec(app.display.gc16_cadence_pages);
        gbf.str(" Pages");
        txt(ctx, Rect.init(inner.x, inner.y +| 128, hw, 30), .body, "GC16 Anti-Ghost Cadence", .left, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x +| hw, inner.y +| 128, hw, 30), .body, gbf.slice(), .right, th.ink, th.surface);
        const cad_pm: u16 = @intCast((@as(u32, @min(app.display.gc16_cadence_pages, device.DisplaySettings.max_gc16_cadence)) * 1000) / device.DisplaySettings.max_gc16_cadence);
        drawTelemetryBar(ctx, Rect.init(inner.x, inner.y +| 166, inner.w, 16), cad_pm, true, null);

        var sbf: BufFmt = .{};
        sbf.u32Dec(app.display.sleep_timeout_s);
        sbf.str(" sec");
        txt(ctx, Rect.init(inner.x, inner.y +| 206, hw, 30), .body, "Auto-Sleep Timeout", .left, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x +| hw, inner.y +| 206, hw, 30), .body, sbf.slice(), .right, th.ink, th.surface);
        const slp_pm: u16 = @intCast((@as(u32, @min(app.display.sleep_timeout_s, device.DisplaySettings.max_sleep_s)) * 1000) / device.DisplaySettings.max_sleep_s);
        drawTelemetryBar(ctx, Rect.init(inner.x, inner.y +| 244, inner.w, 16), slp_pm, false, null);
    }
}

fn drawPower(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const soc: u8 = @min(app.power.soc_pct, 100);
    const charging = app.power.charge_state.isCharging();

    const hc = lo.power_hero_card;
    ui_gfx.drawCardElevated(ctx.surf, hc, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    ui_gfx.drawBatteryIcon(ctx.surf, hc.x +| 20, hc.y +| 18, 48, soc, charging, th.ink, th.surface);

    var soc_bf: BufFmt = .{};
    soc_bf.u32Dec(soc);
    soc_bf.str("%");
    txt(ctx, Rect.init(hc.x +| 80, hc.y +| 14, 130, 52), .display, soc_bf.slice(), .left, th.ink, th.surface);

    if (hc.w > 460) {
        var mv_bf: BufFmt = .{};
        mv_bf.u32Dec(app.power.pack_mv);
        mv_bf.str(" mV \xC2\xB7 ");
        mv_bf.i32Dec(app.power.current_ma);
        mv_bf.str(" mA");
        txt(ctx, Rect.init(hc.x +| 216, hc.y +| 24, hc.w -| 456, 34), .body, mv_bf.slice(), .left, th.muted, th.surface);
        drawPillBtn(ctx, Rect.init(hc.right() -| 228, hc.y +| 22, 208, 38), .caption, app.power.charge_state.label(), charging, th.surface);
    }

    const sb = lo.power_soc_bar;
    drawTelemetryBar(ctx, sb, @as(u16, soc) * 10, false, 800);
    if (sb.w > 220) {
        const tick_x: u16 = sb.x +| 1 +| @as(u16, @intCast((@as(u32, sb.w -| 2) * 800) / 1000)) -| 24;
        txt(ctx, Rect.init(tick_x, sb.bottom() +| 6, 48, 20), .caption, "80%", .center, th.muted, th.surface);
    }

    var pd_bf: BufFmt = .{};
    pd_bf.str("USB-C PD: ");
    pd_bf.u32Dec(app.power.pd_voltage.volts());
    pd_bf.str("V / ");
    pd_bf.u32Dec(app.power.pd_watts);
    pd_bf.str("W");
    drawPillBtn(ctx, Rect.init(sb.x, hc.y +| 140, @min(300, sb.w), 38), .caption, pd_bf.slice(), app.power.pd_watts > 0, th.surface);
    if (sb.w > 620) {
        const hv_ready = app.power.pd_watts >= 20 or app.power.desktop_amp_capable;
        drawPillBtn(ctx, Rect.init(sb.right() -| 300, hc.y +| 140, 300, 38), .caption, if (hv_ready) "HV AMP +/-12V READY" else "HV AMP: NEEDS 20W PD", hv_ready, th.surface);
    }

    const lc = lo.power_limit_card;
    ui_gfx.drawCardElevated(ctx.surf, lc, th.radius_card, th.bg, th.border, 1);
    txt(ctx, Rect.init(lc.x +| 20, lc.y, lc.w -| 140, lc.h), .body, "80% Longevity Charge Limit", .left, th.ink, th.bg);
    if (!lo.power_limit_toggle.isEmpty()) ui_gfx.drawToggle(ctx.surf, lo.power_limit_toggle.x, lo.power_limit_toggle.y, app.power.charge_limit_80_pct, th.accent, th.bg);

    if (!lo.power_telemetry_card.isEmpty()) {
        const tc = lo.power_telemetry_card;
        const inner = tc.insetXY(24, 20);
        const hw = inner.w / 2;
        ui_gfx.drawCardElevated(ctx.surf, tc, th.radius_card, th.surface, th.border, th.card_elevation);
        txt(ctx, Rect.init(inner.x, inner.y, hw, 24), .caption, "2S PACK & SAFETY TELEMETRY", .left, th.muted, th.surface);
        if (inner.w > 460) txt(ctx, Rect.init(inner.x +| hw, inner.y, hw, 24), .caption, "BQ25798 \xC2\xB7 MAX17261 \xC2\xB7 TPS25751S", .right, th.muted, th.surface);
        ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 32, inner.w, th.border, false);

        const v_clamped = std.math.clamp(app.power.pack_mv, device.PowerStatus.min_2s_mv, device.PowerStatus.max_2s_mv);
        const v_pm: u16 = @intCast((@as(u32, v_clamped - device.PowerStatus.min_2s_mv) * 1000) / (device.PowerStatus.max_2s_mv - device.PowerStatus.min_2s_mv));
        var vbf: BufFmt = .{};
        vbf.u32Dec(app.power.pack_mv);
        vbf.str(" mV (6.0-8.4V)");
        txt(ctx, Rect.init(inner.x, inner.y +| 48, hw, 30), .body, "Pack Voltage", .left, th.ink, th.surface);
        txt(ctx, Rect.init(inner.x +| hw, inner.y +| 48, hw, 30), .body, vbf.slice(), .right, th.ink, th.surface);
        drawTelemetryBar(ctx, Rect.init(inner.x, inner.y +| 86, inner.w, 22), v_pm, false, null);

        const health = @min(app.power.health_pct, 100);
        var hbf: BufFmt = .{};
        hbf.u32Dec(health);
        hbf.str("% Nominal");
        txt(ctx, Rect.init(inner.x, inner.y +| 132, hw, 30), .body, "Pack Health", .left, th.ink, th.surface);
        txt(ctx, Rect.init(inner.x +| hw, inner.y +| 132, hw, 30), .body, hbf.slice(), .right, th.ink, th.surface);
        drawTelemetryBar(ctx, Rect.init(inner.x, inner.y +| 170, inner.w, 22), @as(u16, health) * 10, true, null);

        if (tc.h >= 340) {
            var dbf: BufFmt = .{};
            dbf.u32Dec(app.power.cell_delta_mv);
            dbf.str(" mV (");
            dbf.str(if (app.power.cell_delta_mv <= 30) "Balanced)" else "Check)");
            txt(ctx, Rect.init(inner.x, inner.y +| 216, hw, 30), .body, "Cell Balance Delta", .left, th.ink, th.surface);
            txt(ctx, Rect.init(inner.x +| hw, inner.y +| 216, hw, 30), .body, dbf.slice(), .right, th.ink, th.surface);
            drawTelemetryBar(ctx, Rect.init(inner.x, inner.y +| 254, inner.w, 22), @min(app.power.cell_delta_mv *| 10, 1000), true, 300);
        }

        if (tc.h >= 460) {
            ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 306, inner.w, th.border, false);
            var cy_bf: BufFmt = .{};
            cy_bf.u32Dec(app.power.cycle_count);
            cy_bf.str(" Cycles");
            var rt_bf: BufFmt = .{};
            rt_bf.u32Dec(app.power.time_to_empty_min / 60);
            rt_bf.str("h ");
            rt_bf.u32Dec(app.power.time_to_empty_min % 60);
            rt_bf.str("m (");
            rt_bf.u32Dec(app.power.time_to_empty_min);
            rt_bf.str(" min)");
            txt(ctx, Rect.init(inner.x, inner.y +| 324, hw, 24), .caption, "CHARGE CYCLES", .left, th.muted, th.surface);
            txt(ctx, Rect.init(inner.x, inner.y +| 352, hw, 36), .heading, cy_bf.slice(), .left, th.ink, th.surface);
            txt(ctx, Rect.init(inner.x +| hw, inner.y +| 324, hw, 24), .caption, "ESTIMATED RUNTIME", .right, th.muted, th.surface);
            txt(ctx, Rect.init(inner.x +| hw, inner.y +| 352, hw, 36), .heading, rt_bf.slice(), .right, th.ink, th.surface);
        }

        if (!lo.power_amp_card.isEmpty()) {
            const ac = lo.power_amp_card;
            ui_gfx.drawCardElevated(ctx.surf, ac, th.radius_card, th.bg, th.border, 1);
            const pd_pm: u16 = @intCast((@as(u32, @min(app.power.pd_watts, 45)) * 1000) / 45);
            ui_gfx.drawArcGauge(ctx.surf, @as(i32, ac.x) + 66, @as(i32, ac.y) + 74, 42, 8, -135, 270, pd_pm, th.accent, th.track, th.bg);
            var wbf: BufFmt = .{};
            wbf.u32Dec(app.power.pd_watts);
            wbf.str("W");
            txt(ctx, Rect.init(ac.x +| 28, ac.y +| 56, 76, 36), .caption, wbf.slice(), .center, th.ink, th.bg);

            const amp_ready = app.power.pd_watts >= 20 or app.power.desktop_amp_capable;
            txt(ctx, Rect.init(ac.x +| 132, ac.y +| 22, ac.w -| 148, 34), .body, "Desktop HV Amp (+/-12V Rail)", .left, th.ink, th.bg);
            txt(ctx, Rect.init(ac.x +| 132, ac.y +| 60, ac.w -| 148, 28), .body, if (amp_ready) "USB-C PD Ready (>= 20W Negotiated)" else "Portable Mode (Needs USB-C PD >= 20W)", .left, th.muted, th.bg);
            txt(ctx, Rect.init(ac.x +| 132, ac.y +| 98, ac.w -| 148, 24), .caption, "Rev 1.1 J201 Pack Current Cap: 3.0 A Continuous", .left, th.muted, th.bg);
        }
    }
}

fn drawStorage(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const sd = lo.storage_sd_card;
    const sd_total = app.storage.sd_total_mib;
    const sd_used = @min(app.storage.sdUsedMib(), sd_total);
    const sd_pct: u16 = if (sd_total > 0) @intCast((@as(u64, sd_used) * 1000) / sd_total) else 0;

    ui_gfx.drawCardElevated(ctx.surf, sd, th.radius_card, th.surface, th.border, th.card_elevation);
    ui_gfx.drawIcon(ctx.surf, .storage, sd.x +| 20, sd.y +| 18, 32, th.ink, th.surface);
    txt(ctx, Rect.init(sd.x +| 64, sd.y +| 16, sd.w -| 240, 36), .body, if (app.storage.sd_mounted) "microSD Storage" else "microSD Ejected", .left, th.ink, th.surface);
    if (sd.w > 320) drawPillBtn(ctx, Rect.init(sd.right() -| 168, sd.y +| 18, 148, 32), .caption, if (app.storage.sd_mounted) "MOUNTED" else "EJECTED", app.storage.sd_mounted, th.surface);

    const sb = lo.storage_sd_bar;
    if (sb.w > 24) {
        ui_gfx.fillRoundedRect(ctx.surf, sb, 10, th.track);
        if (sd_total > 0) {
            const iw: u64 = sb.w -| 2;
            const segs = [_]struct { mib: u64, dg: ?u8, tint: Color }{
                .{ .mib = app.storage.sd_books_mib, .dg = null, .tint = th.accent },
                .{ .mib = app.storage.sd_audio_mib, .dg = ditherTone(ctx, .strong), .tint = Color.blend4(th.accent, th.track, 11) },
                .{ .mib = app.storage.sd_photos_mib, .dg = ditherTone(ctx, .mid), .tint = Color.blend4(th.accent, th.track, 7) },
                .{ .mib = @as(u64, app.storage.sd_apps_mib) + app.storage.sd_other_mib, .dg = ditherTone(ctx, .soft), .tint = Color.blend4(th.accent, th.track, 4) },
            };
            var cur_x: u16 = sb.x +| 1;
            var rem: u64 = iw;
            for (segs) |sg| {
                const sw: u16 = @intCast(@min((sg.mib * iw) / sd_total, rem));
                if (sw > 0) {
                    const sr = Rect.init(cur_x, sb.y +| 1, sw, sb.h -| 2);
                    if (sg.dg != null and !th.profile.supports_color) {
                        ui_gfx.fillRectDither(ctx.surf, sr, sg.dg.?);
                    } else {
                        ctx.surf.fillRect(sr, sg.tint);
                    }
                    cur_x = cur_x +| sw;
                    rem -= sw;
                }
            }
        }
        ui_gfx.strokeRoundedRect(ctx.surf, sb, 10, 1, th.border_strong);
    }

    var sdbf: BufFmt = .{};
    sdbf.u32Dec(sd_used);
    sdbf.str(" MiB Used (");
    sdbf.u32Dec(sd_pct / 10);
    sdbf.str(".");
    sdbf.u32Dec(sd_pct % 10);
    sdbf.str("%) \xC2\xB7 ");
    sdbf.u32Dec(app.storage.sdFreeMib());
    sdbf.str(" MiB Free");
    txt(ctx, Rect.init(sb.x, sb.bottom() +| 12, sb.w, 28), .body, sdbf.slice(), .left, th.ink, th.surface);

    if (sb.w >= 380 and sd.h >= 240) {
        const items = [_]struct { lbl: []const u8, mib: u32, dg: ?u8, tint: Color }{
            .{ .lbl = "BOOKS", .mib = app.storage.sd_books_mib, .dg = null, .tint = th.accent },
            .{ .lbl = "AUDIO", .mib = app.storage.sd_audio_mib, .dg = ditherTone(ctx, .strong), .tint = Color.blend4(th.accent, th.track, 11) },
            .{ .lbl = "PHOTOS", .mib = app.storage.sd_photos_mib, .dg = ditherTone(ctx, .mid), .tint = Color.blend4(th.accent, th.track, 7) },
            .{ .lbl = "OTHER", .mib = app.storage.sd_apps_mib +| app.storage.sd_other_mib, .dg = ditherTone(ctx, .soft), .tint = Color.blend4(th.accent, th.track, 4) },
        };
        const leg_area = Rect.init(sb.x, sd.y +| 170, sb.w, 68);
        for (items, 0..) |item, idx| {
            const cell = leg_area.gridCell(4, 1, @intCast(idx), 0, 8, 0);
            const sw_r = Rect.init(cell.x, cell.y +| 4, 18, 18);
            if (item.dg != null and !th.profile.supports_color) ui_gfx.fillRectDither(ctx.surf, sw_r, item.dg.?) else ctx.surf.fillRect(sw_r, item.tint);
            ui_gfx.strokeRoundedRect(ctx.surf, sw_r, 3, 1, th.border_strong);
            txt(ctx, Rect.init(cell.x +| 24, cell.y, cell.w -| 24, 24), .caption, item.lbl, .left, th.muted, th.surface);
            var mbf: BufFmt = .{};
            mbf.u32Dec(item.mib);
            mbf.str(" MiB");
            txt(ctx, Rect.init(cell.x, cell.y +| 32, cell.w, 28), .body, mbf.slice(), .left, th.ink, th.surface);
        }
    }

    if (!lo.storage_nor_card.isEmpty()) {
        const nc = lo.storage_nor_card;
        const nor_total = app.storage.nor_total_mib;
        const nor_used = @min(app.storage.nor_used_mib, nor_total);
        const nor_pct: u16 = if (nor_total > 0) @intCast((@as(u64, nor_used) * 1000) / nor_total) else 0;
        ui_gfx.drawCardElevated(ctx.surf, nc, th.radius_card, th.surface, th.border, th.card_elevation);
        txt(ctx, Rect.init(nc.x +| 20, nc.y +| 18, nc.w -| 210, 34), .body, "Octal NOR Flash (64 MiB)", .left, th.ink, th.surface);
        var nbf: BufFmt = .{};
        nbf.u32Dec(nor_used);
        nbf.str(" / ");
        nbf.u32Dec(nor_total);
        nbf.str(" MiB");
        txt(ctx, Rect.init(nc.right() -| 190, nc.y +| 18, 170, 34), .body, nbf.slice(), .right, th.muted, th.surface);
        drawTelemetryBar(ctx, Rect.init(nc.x +| 20, nc.y +| 70, nc.w -| 40, 26), nor_pct, false, null);
        var fbf: BufFmt = .{};
        fbf.u32Dec(app.storage.norFreeMib());
        fbf.str(" MiB Available for Firmware & Assets");
        txt(ctx, Rect.init(nc.x +| 20, nc.y +| 112, nc.w -| 40, 26), .caption, fbf.slice(), .left, th.muted, th.surface);
    }
}

fn drawThermal(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const bn = lo.thermal_banner;
    ui_gfx.drawCardElevated(ctx.surf, bn, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    ui_gfx.drawIcon(ctx.surf, .thermal, bn.x +| 20, bn.y +| 24, 40, th.ink, th.surface);
    txt(ctx, Rect.init(bn.x +| 72, bn.y +| 14, bn.w -| 260, 24), .caption, "THERMAL TIER", .left, th.muted, th.surface);
    txt(ctx, Rect.init(bn.x +| 72, bn.y +| 40, bn.w -| 260, 36), .body, app.thermal.tier.label(), .left, th.ink, th.surface);
    if (bn.w > 340) {
        var pk: [16]u8 = undefined;
        txt(ctx, Rect.init(bn.right() -| 200, bn.y +| 20, 180, 52), .display, device.ThermalTelemetry.formatTempC(app.thermal.peakTempDc(), &pk), .right, th.ink, th.surface);
    }

    const temps = [_]struct { lbl: []const u8, sub: []const u8, dc: i16 }{
        .{ .lbl = "Board TMP1075", .sub = "Mainboard Logic Zone", .dc = app.thermal.board_temp_dc },
        .{ .lbl = "Headphone Amp", .sub = "Discrete +/-12V Stage", .dc = app.thermal.amp_temp_dc },
        .{ .lbl = "EPD HV PMIC", .sub = "TPS651851 Panel Rail", .dc = app.thermal.epd_pmic_temp_dc },
        .{ .lbl = "2S Pack NTC", .sub = "Battery Pack Thermistor", .dc = app.thermal.battery_temp_dc },
    };
    for (temps, 0..) |row, idx| {
        const cr = lo.thermal_cards[idx];
        if (cr.isEmpty()) continue;
        ui_gfx.drawCardElevated(ctx.surf, cr, th.radius_card, th.bg, th.border, 1);
        txt(ctx, Rect.init(cr.x +| 20, cr.y +| 12, cr.w -| 190, 30), .body, row.lbl, .left, th.ink, th.bg);
        if (cr.h >= 92) txt(ctx, Rect.init(cr.x +| 20, cr.y +| 42, cr.w -| 190, 22), .caption, row.sub, .left, th.muted, th.bg);
        var tbuf: [16]u8 = undefined;
        txt(ctx, Rect.init(cr.right() -| 176, cr.y +| 14, 156, 36), .body, device.ThermalTelemetry.formatTempC(row.dc, &tbuf), .right, th.ink, th.bg);
        const clamped_dc: i32 = std.math.clamp(@as(i32, row.dc), 0, 800);
        const pm: u16 = @intCast((@as(u32, @intCast(clamped_dc)) * 1000) / 800);
        drawTelemetryBar(ctx, Rect.init(cr.x +| 20, cr.bottom() -| 30, cr.w -| 40, 18), pm, true, 750);
    }
}

fn drawOta(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const lbl = switch (app.ota.state) {
        .idle => "Ready to Check for Updates",
        .checking => "Checking Update Manifest...",
        .up_to_date => "Firmware is Up to Date",
        .update_available => "Update Available",
        .downloading => "Downloading Inactive Bank...",
        .verifying_signature => "Verifying Ed25519 Signature...",
        .ready_to_reboot => "Ready to Reboot & Swap Bank",
        .rebooting => "Rebooting...",
        .failed => "Update Failed",
    };
    const sc = lo.ota_status_card;
    ui_gfx.drawCardElevated(ctx.surf, sc, th.radius_card, th.surface, th.border, th.card_elevation);
    ui_gfx.drawIcon(ctx.surf, .ota, sc.x +| 20, sc.y +| 16, 32, th.ink, th.surface);
    txt(ctx, Rect.init(sc.x +| 64, sc.y +| 14, sc.w -| 84, 36), .body, lbl, .left, th.ink, th.surface);
    drawTelemetryBar(ctx, Rect.init(sc.x +| 20, sc.y +| 68, sc.w -| 40, 24), @as(u16, @min(app.ota.download_pct, 100)) * 10, true, null);

    if (!lo.ota_action_btn.isEmpty()) {
        const btn_lbl = switch (app.ota.state) {
            .update_available => "DOWNLOAD & APPLY",
            .ready_to_reboot => "REBOOT & SWAP",
            else => "CHECK / APPLY",
        };
        drawPillBtn(ctx, lo.ota_action_btn, .body, btn_lbl, true, th.bg);
    }

    if (!lo.ota_safety_card.isEmpty()) {
        const sf = lo.ota_safety_card;
        const inner = sf.insetXY(24, 20);
        ui_gfx.drawCardElevated(ctx.surf, sf, th.radius_card, th.bg, th.border, 1);
        txt(ctx, Rect.init(inner.x, inner.y, inner.w, 24), .caption, "DUAL-BANK OTA SAFETY", .left, th.muted, th.bg);
        ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 30, inner.w, th.border, false);
        txt(ctx, Rect.init(inner.x, inner.y +| 44, inner.w, 30), .body, if (app.about.active_slot == .bank_a) "Active Slot: Bank A (MRAM_APP_A)" else "Active Slot: Bank B (MRAM_APP_B)", .left, th.ink, th.bg);
        txt(ctx, Rect.init(inner.x, inner.y +| 86, inner.w, 30), .body, "Verification: Ed25519 Signed Manifest", .left, th.muted, th.bg);
        txt(ctx, Rect.init(inner.x, inner.y +| 128, inner.w, 30), .body, if (app.power.allowsOtaUpdate()) "Battery Guard: OK (>= 20% or Charging)" else "Battery Guard: Blocked (< 20%)", .left, th.ink, th.bg);
    }
}

fn drawAbout(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const pc = lo.about_plate_card;
    ui_gfx.drawCardElevated(ctx.surf, pc, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    ui_gfx.drawIcon(ctx.surf, .info, pc.x +| 20, pc.y +| 24, 36, th.ink, th.surface);
    txt(ctx, Rect.init(pc.x +| 70, pc.y +| 20, pc.w -| 220, 38), .heading, app.about.board_name, .left, th.ink, th.surface);
    var sbf: BufFmt = .{};
    sbf.str("SDRAM ");
    sbf.u32Dec(app.about.sdram_mib);
    sbf.str(" MiB \xC2\xB7 Octal NOR ");
    sbf.u32Dec(app.about.nor_mib);
    sbf.str(" MiB");
    txt(ctx, Rect.init(pc.x +| 70, pc.y +| 68, pc.w -| 96, 28), .body, sbf.slice(), .left, th.muted, th.surface);
    if (pc.w > 360) drawPillBtn(ctx, Rect.init(pc.right() -| 152, pc.y +| 20, 132, 36), .caption, if (app.about.active_slot == .bank_a) "BANK A" else "BANK B", true, th.surface);

    if (!lo.about_fw_card.isEmpty()) {
        const fc = lo.about_fw_card;
        const inner = fc.insetXY(24, 20);
        const hw = inner.w / 2;
        ui_gfx.drawCardElevated(ctx.surf, fc, th.radius_card, th.bg, th.border, 1);
        txt(ctx, Rect.init(inner.x, inner.y, inner.w, 24), .caption, "SUBSYSTEM FIRMWARE VERSIONS", .left, th.muted, th.bg);
        const rows = [_]struct { lbl: []const u8, ver: []const u8 }{
            .{ .lbl = "Main OS Firmware", .ver = app.about.firmware_ver },
            .{ .lbl = "ESP32-C6 Wi-Fi Link", .ver = app.about.c6_fw_ver },
            .{ .lbl = "FSC-BT1058 Bluetooth", .ver = app.about.bt_fw_ver },
            .{ .lbl = "XMOS XU316 USB Audio", .ver = app.about.xu316_fw_ver },
        };
        for (rows, 0..) |row, idx| {
            const ry: u16 = inner.y +| 36 +| @as(u16, @intCast(idx)) *| 56;
            if (ry +| 40 > fc.bottom()) break;
            ui_gfx.drawRule(ctx.surf, inner.x, ry, inner.w, th.border, false);
            txt(ctx, Rect.init(inner.x, ry +| 12, hw, 32), .body, row.lbl, .left, th.ink, th.bg);
            txt(ctx, Rect.init(inner.x +| hw, ry +| 12, hw, 32), .body, row.ver, .right, th.ink, th.bg);
        }
    }
}

fn drawFactoryReset(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    txt(ctx, lo.reset_desc, .body, "Erase user settings, Wi-Fi credentials, and pairing keys", .left, th.muted, th.bg);

    const kc = lo.reset_keep_sd_card;
    ui_gfx.drawCardElevated(ctx.surf, kc, th.radius_card, th.surface, th.border, 1);
    txt(ctx, Rect.init(kc.x +| 20, kc.y, kc.w -| 140, kc.h), .body, "Keep microSD Media", .left, th.ink, th.surface);
    if (!lo.reset_keep_sd_toggle.isEmpty()) ui_gfx.drawToggle(ctx.surf, lo.reset_keep_sd_toggle.x, lo.reset_keep_sd_toggle.y, app.reset.keep_sd_media, th.accent, th.surface);

    if ((app.reset.stage == .warning_prompt or app.reset.stage == .final_confirmation) and !lo.reset_modal.isEmpty()) {
        const mr = lo.reset_modal;
        ui_gfx.drawCardElevated(ctx.surf, mr, th.radius_card +| 4, th.surface, th.danger, 3);
        ui_gfx.strokeRoundedRect(ctx.surf, mr, th.radius_card +| 4, 3, th.danger);
        ui_gfx.drawIcon(ctx.surf, .reset, mr.x +| (mr.w / 2) -| 18, mr.y +| 24, 36, th.danger, th.surface);
        const prompt = if (app.reset.stage == .warning_prompt) "PROCEED TO FACTORY RESET?" else "FINAL CONFIRM: ERASE NOW?";
        txt(ctx, Rect.init(mr.x +| 20, mr.y +| 80, mr.w -| 40, 44), if (lo.compact) .body else .heading, prompt, .center, th.ink, th.surface);
        const sub = if (app.reset.keep_sd_media) "microSD books and audio will be preserved" else "All internal settings and SD media will be wiped";
        txt(ctx, Rect.init(mr.x +| 20, mr.y +| 140, mr.w -| 40, 34), .body, sub, .center, th.muted, th.surface);
    }
}

test "settings renderer draws distinct framebuffers across sections, light/dark E-Ink, and rgb565 OLED" {
    const sections = [_]settings_app.Section{
        .root_menu, .wifi,    .bluetooth, .display, .power,
        .storage,   .thermal, .ota,       .about,   .factory_reset,
    };

    var s = settings_app.SettingsApp.init();
    s.wifi.setEnabled(true);
    try s.wifi.addScanResult("StudioNet", -54, 6, .wpa3, true);
    s.bt.setEnabled(true);
    try s.bt.addDevice(1, "Focal Bathys", .ldac, .connected);

    // 1. Gray4 E-Ink (1072x1408) Light & Dark
    const g4_buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(1072, .gray4) * 1408);
    defer std.testing.allocator.free(g4_buf);
    var g4_surf = ui_gfx.Surface.init(1072, 1408, g4_buf, .gray4);

    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_root_light = g4_surf.crc32();

    s.handleAction(.display_toggle_dark_mode);
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_dark });
    const crc_root_dark = g4_surf.crc32();
    s.handleAction(.display_toggle_dark_mode);

    s.handleAction(.{ .open_section = .display });
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_display_gc16 = g4_surf.crc32();
    s.handleAction(.{ .display_set_refresh = .ultra_a2 });
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_display_a2 = g4_surf.crc32();

    s.handleAction(.{ .open_section = .power });
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_power = g4_surf.crc32();

    s.handleAction(.{ .open_section = .factory_reset });
    s.handleAction(.factory_reset_begin);
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_reset = g4_surf.crc32();

    try std.testing.expectEqual(@as(u32, 0), g4_surf.oob_writes);
    try std.testing.expect(crc_root_light != crc_root_dark);
    try std.testing.expect(crc_display_gc16 != crc_display_a2);
    try std.testing.expect(crc_root_light != crc_power);
    try std.testing.expect(crc_power != crc_reset);

    // 2. RGB565 OLED (480x800) with Theme.oled_color across all 10 sections
    const rgb_buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(480, .rgb565) * 800);
    defer std.testing.allocator.free(rgb_buf);
    var rgb_surf = ui_gfx.Surface.init(480, 800, rgb_buf, .rgb565);
    for (sections) |sec| {
        s.section = sec;
        _ = draw(&s, .{ .surf = &rgb_surf, .theme = &ui_gfx.Theme.oled_color });
    }
    try std.testing.expectEqual(@as(u32, 0), rgb_surf.oob_writes);
    try std.testing.expect(rgb_surf.has_dirty);
}

test "settings renderer survives narrow canvases and clamped extreme storage/slider values" {
    var s = settings_app.SettingsApp.init();
    s.wifi.setEnabled(true);
    try s.wifi.addScanResult("EdgeAP", -65, 1, .wpa3, true);
    s.bt.setEnabled(true);
    try s.bt.addDevice(1, "Headphones", .ldac, .connected);
    s.storage.nor_total_mib = 64;
    s.storage.nor_used_mib = std.math.maxInt(u32);
    s.storage.sd_total_mib = 128;
    s.storage.sd_books_mib = 9999;
    s.display.frontlight_warm_pct = 255;
    s.display.frontlight_cool_pct = 255;
    s.power.soc_pct = 255;
    s.ota.download_pct = 255;
    s.reset.stage = .final_confirmation;

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
    };
    const sections = [_]settings_app.Section{
        .root_menu, .wifi,    .bluetooth, .display, .power,
        .storage,   .thermal, .ota,       .about,   .factory_reset,
    };

    for (dims) |d| {
        const buf_len = ui_gfx.Surface.bytesPerRow(d.w, .gray4) * d.h;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var surf = ui_gfx.Surface.init(d.w, d.h, buf, .gray4);
        for (sections) |sec| {
            s.section = sec;
            _ = draw(&s, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
        }
        s.storage.sd_total_mib = 0;
        s.storage.nor_total_mib = 0;
        s.section = .storage;
        _ = draw(&s, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_dark });
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}
