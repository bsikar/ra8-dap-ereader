//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete display-agnostic Dieter Rams / Braun Settings renderer powered by
//! `ui_gfx.RenderCtx`, baked 4-bit AA Liberation 2 fonts, semantic `Theme`
//! tokens (`epaper_light`, `epaper_dark`), and single-source
//! `layout.Layout` geometry (zero `anytype`, zero raw `u4`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_app = @import("app.zig");
const device = @import("device.zig");
const interaction = @import("interaction.zig");
const layout = @import("layout.zig");
const details = @import("render_details.zig");

const Rect = ui_gfx.Rect;
const Color = ui_gfx.Color;
const RenderCtx = ui_gfx.RenderCtx;
const Layout = layout.Layout;

const menu_sections = [_]settings_app.Section{
    .wifi, .bluetooth, .display, .power, .storage, .thermal, .ota, .about, .factory_reset,
};
const waveform_prefs = [_]device.RefreshPreference{ .quality_gc16, .balanced_gc4, .fast_du, .ultra_a2 };

pub const BufFmt = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    pub fn str(self: *BufFmt, s: []const u8) void {
        const n = @min(s.len, self.buf.len - self.len);
        @memcpy(self.buf[self.len..][0..n], s[0..n]);
        self.len += n;
    }

    pub fn u32Dec(self: *BufFmt, val: u32) void {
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

    pub fn i32Dec(self: *BufFmt, val: i32) void {
        if (val < 0) self.str("-");
        self.u32Dec(@intCast(@abs(val)));
    }

    pub fn dec2(self: *BufFmt, val: u32) void {
        if (val < 10) self.str("0");
        self.u32Dec(val);
    }

    pub fn slice(self: *const BufFmt) []const u8 {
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
        .storage => details.drawStorage(app, ctx, &lo),
        .thermal => details.drawThermal(app, ctx, &lo),
        .ota => details.drawOta(app, ctx, &lo),
        .about => details.drawAbout(app, ctx, &lo),
        .factory_reset => details.drawFactoryReset(app, ctx, &lo),
    }
    return .{ .section = app.section, .dark_mode = ctx.theme.is_dark };
}

pub fn txt(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, s: []const u8, al: ui_gfx.TextAlign, fg: Color, bg: Color) void {
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(role), r, s, al, fg, bg);
}

pub fn drawPillBtn(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, text: []const u8, filled: bool, bg_surface: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const rad = @min(ctx.theme.radius_pill, r.h / 2);
    const fill_c = if (filled) ctx.theme.accent else bg_surface;
    const fg_c = if (filled) ctx.theme.accent_fg else ctx.theme.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, ctx.theme.border_strong);
    txt(ctx, r.insetXY(8, 0), role, text, .center, fg_c, fill_c);
}

pub fn ditherTone(ctx: RenderCtx, level: enum { soft, mid, strong }) u8 {
    return if (ctx.theme.is_dark) switch (level) {
        .soft => 96,
        .mid => 148,
        .strong => 204,
    } else switch (level) {
        .soft => 228,
        .mid => 168,
        .strong => 76,
    };
}

pub fn drawTelemetryBar(ctx: RenderCtx, r: Rect, permille: u16, dither_fill: bool, marker_pm: ?u16) void {
    if (r.w < 12 or r.h < 8) return;
    const rad = r.h / 2;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, ctx.theme.track);
    const iw = r.w -| 2;
    const clamped: u16 = @min(permille, 1000);
    const fw: u16 = @intCast((@as(u32, iw) * clamped) / 1000);
    if (fw > 0 and r.h > 2) {
        const fill_r = Rect.init(r.x +| 1, r.y +| 1, fw, r.h -| 2);
        if (dither_fill) {
            ui_gfx.fillRoundedRectDither(ctx.surf, fill_r, fill_r.h / 2, ditherTone(ctx, .strong));
        } else {
            ui_gfx.fillRoundedRect(ctx.surf, fill_r, fill_r.h / 2, ctx.theme.accent);
        }
    }
    ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, ctx.theme.border_strong);
    if (marker_pm) |mp| {
        const mx: u16 = r.x +| 1 +| @as(u16, @intCast((@as(u32, iw) * @min(mp, 1000)) / 1000));
        ctx.surf.fillRect(Rect.init(mx, r.y +| 2, 2, r.h -| 4), if (clamped >= mp) ctx.theme.accent_fg else ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(mx, r.bottom(), 2, 5), ctx.theme.muted);
    }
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
            if (app.power.soc_pct) |soc| {
                bf.u32Dec(@min(soc, 100));
                bf.str("%");
                if (app.power.pd_watts) |pw| {
                    if (pw > 0) {
                        if (app.power.pdVolts()) |pv| {
                            bf.str(" \xC2\xB7 ");
                            bf.u32Dec(pv);
                            bf.str("V PD");
                        }
                        break :blk bf.slice();
                    }
                }
                if (app.power.charge_state) |cs| {
                    bf.str(" \xC2\xB7 ");
                    bf.str(cs.label());
                }
                break :blk bf.slice();
            }
            if (app.power.pd_watts) |pw| {
                if (pw > 0) {
                    bf.str("-- \xC2\xB7 ");
                    bf.u32Dec(pw);
                    bf.str("W PD");
                    break :blk bf.slice();
                }
            }
            break :blk "--";
        },
        .storage => if (!app.storage.sd_present)
            "No SD card"
        else if (!app.storage.sd_mounted)
            "SD ejected"
        else if (!app.storage.stats_valid)
            "SD mounted"
        else blk: {
            bf.u32Dec(app.storage.sdFreeMib() / 1024);
            bf.str(" GiB free");
            break :blk bf.slice();
        },
        .thermal => blk: {
            var tbuf: [16]u8 = undefined;
            bf.str(device.ThermalTelemetry.formatOptTempC(app.thermal.peakTempDc(), &tbuf));
            if (app.thermal.tier) |tier| {
                bf.str(" \xC2\xB7 ");
                bf.str(tier.label());
            }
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
    } else {
        ui_gfx.drawIcon(ctx.surf, .settings, 26, 20, 28, th.ink, th.surface);
        txt(ctx, lo.header_root_title, title_role, app.section.title(), .left, th.ink, th.surface);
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
            .wifi => ui_gfx.drawWifiIcon(ctx.surf, cur_x, icon_y, icon_sz, app.wifi.connectedSignalBars(), th.ink, row_bg),
            .power => ui_gfx.drawBatteryIcon(ctx.surf, cur_x, icon_y, icon_sz, @min(app.power.soc_pct orelse 0, 100), app.power.isCharging(), th.ink, row_bg),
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
        txt(ctx, lo.root_summary_label, .caption, "SYSTEM OVERVIEW", .left, th.muted, th.bg);
        ui_gfx.drawCardElevated(ctx.surf, sr, th.radius_card, th.surface, th.border, 1);

        const soc_icon: u8 = @min(app.power.soc_pct orelse 0, 100);
        var b0: BufFmt = .{};
        if (app.power.soc_pct) |soc| {
            b0.u32Dec(@min(soc, 100));
            b0.str("%");
        } else {
            b0.str("--");
        }
        var b1: BufFmt = .{};
        if (app.power.pack_mv) |mv| {
            b1.u32Dec(mv);
            b1.str(" mV");
        } else {
            b1.str("-- mV");
        }
        b1.str(" \xC2\xB7 ");
        if (app.power.pd_watts) |pw| {
            b1.u32Dec(pw);
            b1.str("W");
        } else {
            b1.str("--");
        }
        var b2: [16]u8 = undefined;
        const cells = [_]struct { lbl: []const u8, val: []const u8, sub: []const u8, kind: ui_gfx.IconKind }{
            .{ .lbl = "BATTERY", .val = b0.slice(), .sub = b1.slice(), .kind = .battery },
            .{ .lbl = "WAVEFORM", .val = app.display.refresh_pref.shortCode(), .sub = if (app.display.dark_mode) "Dark" else "Light", .kind = if (app.display.dark_mode) .moon else .sun },
            .{ .lbl = "TEMPERATURE", .val = device.ThermalTelemetry.formatOptTempC(app.thermal.peakTempDc(), &b2), .sub = if (app.thermal.tier) |t| t.label() else "--", .kind = .thermal },
            .{ .lbl = "FIRMWARE", .val = app.about.firmware_ver, .sub = if (app.about.active_slot == .bank_a) "Bank A" else "Bank B", .kind = .info },
        };
        for (cells, 0..) |cell, idx| {
            const cr = lo.root_summary_cells[idx];
            if (idx > 0) ctx.surf.vline(cr.x, cr.y +| 20, cr.h -| 40, th.border);
            if (idx == 0) {
                ui_gfx.drawBatteryIcon(ctx.surf, cr.x +| 16, cr.y +| 16, 26, soc_icon, app.power.isCharging(), th.ink, th.surface);
            } else {
                ui_gfx.drawIcon(ctx.surf, cell.kind, cr.x +| 16, cr.y +| 16, 26, th.ink, th.surface);
            }
            txt(ctx, Rect.init(cr.x +| 48, cr.y +| 16, cr.w -| 60, 26), .caption, cell.lbl, .left, th.muted, th.surface);
            txt(ctx, Rect.init(cr.x +| 16, cr.y +| 54, cr.w -| 32, 42), .heading, cell.val, .left, th.ink, th.surface);
            txt(ctx, Rect.init(cr.x +| 16, cr.y +| 104, cr.w -| 32, 26), .caption, cell.sub, .left, th.muted, th.surface);
        }
    }
}

fn drawWifi(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const tc = lo.wifi_toggle_card;
    const scan_r = interaction.wifiScanBtnRect(lo);
    const disc_r = interaction.wifiDisconnectBtnRect(lo);
    ui_gfx.drawCardElevated(ctx.surf, tc, th.radius_card, th.surface, th.border, 1);
    ui_gfx.drawWifiIcon(ctx.surf, tc.x +| 16, tc.y +| 18, 32, app.wifi.connectedSignalBars(), th.ink, th.surface);
    const wifi_title_end: u16 = if (app.wifi.state == .connected and !disc_r.isEmpty())
        disc_r.x -| 8
    else if (app.wifi.enabled and !scan_r.isEmpty())
        scan_r.x -| 8
    else
        lo.wifi_toggle.x -| 12;
    txt(ctx, Rect.init(tc.x +| 60, tc.y, wifi_title_end -| (tc.x +| 60), tc.h), .body, "Wi-Fi", .left, th.ink, th.surface);
    if (app.wifi.state == .connected and !disc_r.isEmpty()) {
        drawPillBtn(ctx, disc_r, .caption, if (lo.compact) "LEAVE" else "DISCONNECT", false, th.surface);
    }
    if (app.wifi.enabled and !scan_r.isEmpty()) {
        drawPillBtn(ctx, scan_r, .caption, if (app.wifi.state == .scanning) "SCANNING" else "SCAN", app.wifi.state == .scanning, th.surface);
    }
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
    if (sc.w > 340) {
        var ibf: BufFmt = .{};
        if (app.wifi.state == .connected) {
            if (app.wifi.rssi_dbm) |r| {
                ibf.i32Dec(r);
                ibf.str(" dBm");
            } else {
                ibf.str("-- dBm");
            }
            ibf.str(" \xC2\xB7 SNR ");
            if (app.wifi.snrDb()) |snr| {
                ibf.u32Dec(snr);
                ibf.str(" dB");
            } else {
                ibf.str("-- dB");
            }
            if (app.wifi.link_rate_mbps) |mbps| {
                ibf.str(" \xC2\xB7 ");
                ibf.u32Dec(mbps);
                ibf.str(" Mbps");
            } else if (app.wifi.ipv4().len > 0) {
                ibf.str(" \xC2\xB7 ");
                ibf.str(app.wifi.ipv4());
            }
        } else {
            ibf.str("-- dBm \xC2\xB7 SNR -- dB");
        }
        txt(ctx, Rect.init(sc.x +| 202, sc.y, sc.w -| 218, sc.h), if (lo.compact) .caption else .body, ibf.slice(), .right, th.muted, th.bg);
    }
    ui_gfx.drawRule(ctx.surf, sc.x, sc.bottom() +| 12, sc.w, th.border, false);

    if (app.wifi.ap_count == 0) {
        const er = lo.wifiApRow(0);
        if (!er.isEmpty()) {
            ui_gfx.drawCardElevated(ctx.surf, er, th.radius_card, th.bg, th.border, 0);
            const msg = if (!app.wifi.enabled)
                "Wi-Fi is off"
            else if (app.wifi.state == .scanning)
                "Scanning for networks..."
            else
                "No networks found";
            txt(ctx, er.insetXY(20, 0), .body, msg, .center, th.muted, th.bg);
        }
        return;
    }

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
        if (ap.snrDb()) |snr| {
            rbf.str(" \xC2\xB7 SNR ");
            rbf.u32Dec(snr);
            rbf.str(" dB");
        }
        if (ap.saved) rbf.str(" \xC2\xB7 Saved");
        txt(ctx, Rect.init(rr.x +| 60, rr.y +| 38, txt_w, 24), .caption, rbf.slice(), .left, th.muted, row_bg);
        const act_r = interaction.wifiApActionRect(rr);
        if (!act_r.isEmpty()) {
            const is_conn = app.wifi.state == .connected and std.mem.eql(u8, ap.ssid(), app.wifi.connectedSsid());
            const pill_lbl = if (is_conn) "DISCONNECT" else if (sel) "CONNECT" else ap.security.label();
            drawPillBtn(ctx, act_r, .caption, pill_lbl, is_conn or sel, row_bg);
        }
    }
}

fn drawSignalBars(ctx: RenderCtx, x: u16, y: u16, bars: u8) void {
    const th = ctx.theme;
    var b: u8 = 0;
    while (b < 4) : (b += 1) {
        const bh: u16 = 6 + @as(u16, b) * 5;
        const bx: u16 = x +| @as(u16, b) * 7;
        const by: u16 = y +| (21 -| bh);
        const c = if (b < bars) th.ink else th.track;
        ui_gfx.fillRoundedRect(ctx.surf, Rect.init(bx, by, 5, bh), 1, c);
    }
}

fn drawBluetooth(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const tc = lo.bt_toggle_card;
    const scan_r = interaction.btScanBtnRect(lo);
    const disc_r = interaction.btDisconnectBtnRect(lo);
    const codec_card = interaction.btCodecCardRect(lo);
    const has_conn = app.bt.connectedDevice() != null;
    ui_gfx.drawCardElevated(ctx.surf, tc, th.radius_card, th.surface, th.border, 1);
    ui_gfx.drawIcon(ctx.surf, .bluetooth, tc.x +| 16, tc.y +| 18, 32, th.ink, th.surface);
    const bt_title_end: u16 = if (has_conn and !disc_r.isEmpty())
        disc_r.x -| 8
    else if (app.bt.enabled and !scan_r.isEmpty())
        scan_r.x -| 8
    else
        lo.bt_toggle.x -| 12;
    txt(ctx, Rect.init(tc.x +| 60, tc.y, bt_title_end -| (tc.x +| 60), tc.h), .body, if (lo.compact) "Bluetooth" else "Bluetooth Audio", .left, th.ink, th.surface);
    if (has_conn and !disc_r.isEmpty()) {
        drawPillBtn(ctx, disc_r, .caption, "DISCONNECT", false, th.surface);
    }
    if (app.bt.enabled and !scan_r.isEmpty()) {
        drawPillBtn(ctx, scan_r, .caption, if (app.bt.discovering) "SCANNING" else "SCAN", app.bt.discovering, th.surface);
    }
    if (!lo.bt_toggle.isEmpty()) ui_gfx.drawToggle(ctx.surf, lo.bt_toggle.x, lo.bt_toggle.y, app.bt.enabled, th.accent, th.surface);

    if (app.bt.device_count == 0) {
        const er = lo.btDeviceRow(0);
        if (!er.isEmpty() and (codec_card.isEmpty() or er.bottom() +| 12 <= codec_card.y)) {
            ui_gfx.drawCardElevated(ctx.surf, er, th.radius_card, th.bg, th.border, 0);
            const msg = if (!app.bt.enabled)
                "Bluetooth is off"
            else if (app.bt.discovering)
                "Searching for devices..."
            else
                "No paired devices";
            txt(ctx, er.insetXY(20, 0), .body, msg, .center, th.muted, th.bg);
        }
    } else {
        var i: usize = 0;
        while (i < app.bt.device_count) : (i += 1) {
            const rr = lo.btDeviceRow(i);
            if (rr.isEmpty()) break;
            if (!codec_card.isEmpty() and rr.bottom() +| 12 > codec_card.y) break;
            const dev = &app.bt.devices[i];
            const conn = (dev.state == .connected);
            const row_bg = if (conn) th.surface else th.bg;
            ui_gfx.drawCardElevated(ctx.surf, rr, th.radius_card, row_bg, if (conn) th.border_strong else th.border, if (conn) th.card_elevation else 1);
            ui_gfx.drawIcon(ctx.surf, .bluetooth, rr.x +| 16, rr.y +| 22, 30, th.ink, row_bg);
            const pill_w: u16 = if (rr.w > 340) 156 else 0;
            const bars_w: u16 = if (rr.w > 420) 36 else 0;
            const txt_w = rr.w -| (76 +| pill_w +| bars_w);
            txt(ctx, Rect.init(rr.x +| 58, rr.y +| 8, txt_w, 32), .body, dev.name(), .left, th.ink, row_bg);
            var cbf: BufFmt = .{};
            cbf.str(dev.preferred_codec.label());
            if (dev.bitrate_kbps) |kbps| {
                cbf.str(" ");
                cbf.u32Dec(kbps);
                cbf.str("k");
            }
            cbf.str(" \xC2\xB7 ");
            if (dev.rssi_dbm) |r| {
                cbf.i32Dec(r);
                cbf.str(" dBm");
            } else {
                cbf.str("-- dBm");
            }
            if (dev.snr_db) |snr| {
                cbf.str(" \xC2\xB7 SNR ");
                cbf.u32Dec(snr);
                cbf.str(" dB");
            }
            if (dev.link_quality_pct) |lq| {
                cbf.str(" \xC2\xB7 LQ ");
                cbf.u32Dec(lq);
                cbf.str("%");
            }
            if (dev.battery_pct) |bp| {
                cbf.str(" \xC2\xB7 ");
                cbf.u32Dec(@min(bp, 100));
                cbf.str("%");
            }
            txt(ctx, Rect.init(rr.x +| 58, rr.y +| 42, txt_w, 24), .caption, cbf.slice(), .left, th.muted, row_bg);
            if (bars_w > 0) {
                drawSignalBars(ctx, rr.right() -| (pill_w +| bars_w +| 16), rr.y +| 26, dev.signalBars());
            }
            if (pill_w > 0) {
                const st_lbl = switch (dev.state) {
                    .connected => "DISCONNECT",
                    .pairing => "PAIRING...",
                    .paired => "CONNECT",
                    .discovered => "CONNECT",
                };
                drawPillBtn(ctx, Rect.init(rr.right() -| (pill_w +| 14), rr.y +| 19, pill_w, 36), .caption, st_lbl, conn, row_bg);
            }
        }
    }

    if (!codec_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, codec_card, th.radius_card, th.surface, th.border, 1);
        const pad_x: u16 = if (lo.compact) 12 else 16;
        txt(ctx, Rect.init(codec_card.x +| pad_x, codec_card.y +| 10, codec_card.w / 2, 24), .caption, "AUDIO CODEC", .left, th.muted, th.surface);
        txt(ctx, Rect.init(codec_card.x +| codec_card.w / 2, codec_card.y +| 10, codec_card.w / 2 -| pad_x, 24), .caption, app.bt.active_codec.label(), .right, th.ink, th.surface);
        for (interaction.bt_codecs, 0..) |codec, c_idx| {
            const pr = interaction.btCodecPillRect(lo, c_idx);
            drawPillBtn(ctx, pr, .caption, codec.label(), app.bt.active_codec == codec, th.surface);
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
        txt(ctx, lo.disp_swatch_label, .caption, "WAVEFORM", .left, th.muted, th.bg);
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

    // Display Settings Summary Card
    if (!lo.disp_spec_card.isEmpty()) {
        const sp = lo.disp_spec_card;
        const inner = sp.insetXY(24, 20);
        const hw = inner.w / 2;
        ui_gfx.drawCardElevated(ctx.surf, sp, th.radius_card, th.surface, th.border, th.card_elevation);
        txt(ctx, Rect.init(inner.x, inner.y, inner.w, 22), .caption, "REFRESH & SLEEP", .left, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x, inner.y +| 24, inner.w, 38), .heading, "1072 x 1448 \xC2\xB7 300 PPI", .left, th.ink, th.surface);
        ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 68, inner.w, th.border, false);

        txt(ctx, Rect.init(inner.x, inner.y +| 82, hw, 30), .body, "Grayscale Depth", .left, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x +| hw, inner.y +| 82, hw, 30), .body, "16-Level Monochrome", .right, th.ink, th.surface);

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
    const soc_icon: u8 = @min(app.power.soc_pct orelse 0, 100);
    const charging = app.power.isCharging();

    const hc = lo.power_hero_card;
    ui_gfx.drawCardElevated(ctx.surf, hc, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    ui_gfx.drawBatteryIcon(ctx.surf, hc.x +| 20, hc.y +| 18, 48, soc_icon, charging, th.ink, th.surface);

    var soc_bf: BufFmt = .{};
    if (app.power.soc_pct) |soc| {
        soc_bf.u32Dec(@min(soc, 100));
        soc_bf.str("%");
    } else {
        soc_bf.str("--");
    }
    txt(ctx, Rect.init(hc.x +| 80, hc.y +| 14, 130, 52), .display, soc_bf.slice(), .left, th.ink, th.surface);

    if (hc.w > 460) {
        var mv_bf: BufFmt = .{};
        if (app.power.pack_mv) |mv| {
            mv_bf.u32Dec(mv);
            mv_bf.str(" mV");
        } else {
            mv_bf.str("-- mV");
        }
        mv_bf.str(" \xC2\xB7 ");
        if (app.power.current_ma) |ma| {
            mv_bf.i32Dec(ma);
            mv_bf.str(" mA");
        } else {
            mv_bf.str("-- mA");
        }
        txt(ctx, Rect.init(hc.x +| 216, hc.y +| 24, hc.w -| 456, 34), .body, mv_bf.slice(), .left, th.muted, th.surface);
        const cs_lbl = if (app.power.charge_state) |cs| cs.label() else "--";
        drawPillBtn(ctx, Rect.init(hc.right() -| 228, hc.y +| 22, 208, 38), .caption, cs_lbl, charging, th.surface);
    }

    const sb = lo.power_soc_bar;
    const soc_pm: u16 = if (app.power.soc_pct) |soc| @as(u16, @min(soc, 100)) * 10 else 0;
    drawTelemetryBar(ctx, sb, soc_pm, false, 800);
    if (sb.w > 220) {
        const tick_x: u16 = sb.x +| 1 +| @as(u16, @intCast((@as(u32, sb.w -| 2) * 800) / 1000)) -| 24;
        txt(ctx, Rect.init(tick_x, sb.bottom() +| 6, 48, 20), .caption, "80%", .center, th.muted, th.surface);
    }

    var pd_bf: BufFmt = .{};
    pd_bf.str("USB-C PD: ");
    const pd_active = (app.power.pd_watts orelse 0) > 0;
    if (app.power.pd_watts) |pw| {
        if (app.power.pdVolts()) |pv| {
            pd_bf.u32Dec(pv);
            pd_bf.str("V / ");
        }
        pd_bf.u32Dec(pw);
        pd_bf.str("W");
    } else {
        pd_bf.str("--");
    }
    drawPillBtn(ctx, Rect.init(sb.x, hc.y +| 140, @min(300, sb.w), 38), .caption, pd_bf.slice(), pd_active, th.surface);
    if (sb.w > 620) {
        const hv_ready = app.power.desktop_amp_capable or (app.power.pd_watts orelse 0) >= 20;
        const hv_lbl = if (hv_ready)
            "HV AMP +/-12V READY"
        else if (app.power.pd_watts != null)
            "HV AMP: NEEDS 20W PD"
        else
            "HV AMP: LOCKED";
        drawPillBtn(ctx, Rect.init(sb.right() -| 300, hc.y +| 140, 300, 38), .caption, hv_lbl, hv_ready, th.surface);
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
        txt(ctx, Rect.init(inner.x, inner.y, inner.w, 24), .caption, "BATTERY HEALTH & POWER", .left, th.muted, th.surface);
        ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 32, inner.w, th.border, false);

        var vbf: BufFmt = .{};
        const v_pm: u16 = if (app.power.pack_mv) |mv| blk: {
            vbf.u32Dec(mv);
            vbf.str(" mV (6.0-8.4V)");
            const vc = std.math.clamp(mv, device.PowerStatus.min_2s_mv, device.PowerStatus.max_2s_mv);
            break :blk @intCast((@as(u32, vc - device.PowerStatus.min_2s_mv) * 1000) / (device.PowerStatus.max_2s_mv - device.PowerStatus.min_2s_mv));
        } else blk: {
            vbf.str("-- mV");
            break :blk 0;
        };
        txt(ctx, Rect.init(inner.x, inner.y +| 48, hw, 30), .body, "Pack Voltage", .left, th.ink, th.surface);
        txt(ctx, Rect.init(inner.x +| hw, inner.y +| 48, hw, 30), .body, vbf.slice(), .right, th.ink, th.surface);
        drawTelemetryBar(ctx, Rect.init(inner.x, inner.y +| 86, inner.w, 22), v_pm, false, null);

        var hbf: BufFmt = .{};
        const h_pm: u16 = if (app.power.health_pct) |hp| blk: {
            const clamped = @min(hp, 100);
            hbf.u32Dec(clamped);
            hbf.str("% Nominal");
            break :blk @as(u16, clamped) * 10;
        } else blk: {
            hbf.str("--");
            break :blk 0;
        };
        txt(ctx, Rect.init(inner.x, inner.y +| 132, hw, 30), .body, "Pack Health", .left, th.ink, th.surface);
        txt(ctx, Rect.init(inner.x +| hw, inner.y +| 132, hw, 30), .body, hbf.slice(), .right, th.ink, th.surface);
        drawTelemetryBar(ctx, Rect.init(inner.x, inner.y +| 170, inner.w, 22), h_pm, true, null);

        if (tc.h >= 340) {
            var dbf: BufFmt = .{};
            const d_pm: u16 = if (app.power.cell_delta_mv) |dmv| blk: {
                dbf.u32Dec(dmv);
                dbf.str(" mV (");
                dbf.str(if (dmv <= 30) "Balanced)" else "Check)");
                break :blk @min(dmv *| 10, 1000);
            } else blk: {
                dbf.str("--");
                break :blk 0;
            };
            txt(ctx, Rect.init(inner.x, inner.y +| 216, hw, 30), .body, "Cell Balance Delta", .left, th.ink, th.surface);
            txt(ctx, Rect.init(inner.x +| hw, inner.y +| 216, hw, 30), .body, dbf.slice(), .right, th.ink, th.surface);
            drawTelemetryBar(ctx, Rect.init(inner.x, inner.y +| 254, inner.w, 22), d_pm, true, 300);
        }

        if (tc.h >= 460) {
            ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 306, inner.w, th.border, false);
            var cy_bf: BufFmt = .{};
            if (app.power.cycle_count) |cc| {
                cy_bf.u32Dec(cc);
                cy_bf.str(" Cycles");
            } else {
                cy_bf.str("--");
            }
            var rt_bf: BufFmt = .{};
            if (app.power.time_to_empty_min) |tte| {
                rt_bf.u32Dec(tte / 60);
                rt_bf.str("h ");
                rt_bf.u32Dec(tte % 60);
                rt_bf.str("m (");
                rt_bf.u32Dec(tte);
                rt_bf.str(" min)");
            } else {
                rt_bf.str("--");
            }
            txt(ctx, Rect.init(inner.x, inner.y +| 324, hw, 24), .caption, "CHARGE CYCLES", .left, th.muted, th.surface);
            txt(ctx, Rect.init(inner.x, inner.y +| 352, hw, 36), .heading, cy_bf.slice(), .left, th.ink, th.surface);
            txt(ctx, Rect.init(inner.x +| hw, inner.y +| 324, hw, 24), .caption, "ESTIMATED RUNTIME", .right, th.muted, th.surface);
            txt(ctx, Rect.init(inner.x +| hw, inner.y +| 352, hw, 36), .heading, rt_bf.slice(), .right, th.ink, th.surface);
        }

        if (!lo.power_amp_card.isEmpty()) {
            const ac = lo.power_amp_card;
            ui_gfx.drawCardElevated(ctx.surf, ac, th.radius_card, th.bg, th.border, 1);
            var wbf: BufFmt = .{};
            const pd_pm: u16 = if (app.power.pd_watts) |pw| blk: {
                wbf.u32Dec(pw);
                wbf.str("W");
                break :blk @intCast((@as(u32, @min(pw, 45)) * 1000) / 45);
            } else blk: {
                wbf.str("--");
                break :blk 0;
            };
            ui_gfx.drawArcGauge(ctx.surf, @as(i32, ac.x) + 66, @as(i32, ac.y) + 74, 42, 8, -135, 270, pd_pm, th.accent, th.track, th.bg);
            txt(ctx, Rect.init(ac.x +| 28, ac.y +| 56, 76, 36), .caption, wbf.slice(), .center, th.ink, th.bg);

            const amp_ready = app.power.desktop_amp_capable or (app.power.pd_watts orelse 0) >= 20;
            txt(ctx, Rect.init(ac.x +| 132, ac.y +| 22, ac.w -| 148, 34), .body, "Desktop Amp (+/-12V)", .left, th.ink, th.bg);
            const amp_sub = if (amp_ready)
                "USB-C PD Ready (>= 20W)"
            else if (app.power.pd_watts != null)
                "Portable Mode (Needs 20W PD)"
            else
                "Locked (Awaiting PD telemetry)";
            txt(ctx, Rect.init(ac.x +| 132, ac.y +| 60, ac.w -| 148, 28), .body, amp_sub, .left, th.muted, th.bg);
            txt(ctx, Rect.init(ac.x +| 132, ac.y +| 98, ac.w -| 148, 24), .caption, "Continuous pack limit: 3.0 A", .left, th.muted, th.bg);
        }
    }
}

test "settings renderer draws distinct framebuffers across sections and full/compact light/dark E-Ink" {
    const sections = [_]settings_app.Section{
        .root_menu, .wifi,    .bluetooth, .display, .power,
        .storage,   .thermal, .ota,       .about,   .factory_reset,
    };

    var s = settings_app.SettingsApp.init();

    // 1. Gray4 E-Ink (1072x1408): unpolled honest defaults vs live telemetry & Light/Dark
    const g4_buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(1072, .gray4) * 1408);
    defer std.testing.allocator.free(g4_buf);
    var g4_surf = ui_gfx.Surface.init(1072, 1408, g4_buf, .gray4);

    // Unpolled boot state (null telemetry, 0 networks, 0 BT devices, no SD) renders cleanly.
    for (sections) |sec| {
        s.section = sec;
        _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    }
    s.section = .root_menu;
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_unpolled = g4_surf.crc32();

    // Populate test-only live telemetry fixtures.
    s.wifi.setEnabled(true);
    try s.wifi.addScanResult("StudioNet", -54, 6, .wpa3, true);
    _ = s.wifi.connectSelected();
    s.wifi.onConnected("192.0.2.10");
    s.handleAction(.{ .update_wifi_radio = .{ .rssi_dbm = -54, .noise_floor_dbm = -92, .channel = 6, .link_rate_mbps = 72 } });
    s.bt.setEnabled(true);
    try s.bt.addDevice(1, "Focal Bathys", .ldac, .connected);
    s.handleAction(.{ .update_bt_radio = .{ .device_id = 1, .telemetry = .{ .rssi_dbm = -62, .snr_db = 28, .link_quality_pct = 94, .bitrate_kbps = 990, .battery_pct = 85 } } });
    s.handleAction(.{ .update_power = .{
        .soc_pct = 82,
        .pack_mv = 7800,
        .current_ma = -280,
        .health_pct = 100,
        .charge_state = .discharging,
        .pd_watts = 0,
    } });
    s.handleAction(.{ .update_thermal = .{ .amp_temp_dc = 340, .battery_temp_dc = 260, .tier = .normal } });

    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_root_light = g4_surf.crc32();
    try std.testing.expect(crc_unpolled != crc_root_light);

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

    // 2. Compact 480x800 gray4 E-Ink (epaper_dark) across all 10 sections
    const cmp_buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(480, .gray4) * 800);
    defer std.testing.allocator.free(cmp_buf);
    var cmp_surf = ui_gfx.Surface.init(480, 800, cmp_buf, .gray4);
    for (sections) |sec| {
        s.section = sec;
        _ = draw(&s, .{ .surf = &cmp_surf, .theme = &ui_gfx.Theme.epaper_dark });
    }
    try std.testing.expectEqual(@as(u32, 0), cmp_surf.oob_writes);
    try std.testing.expect(cmp_surf.has_dirty);
}

test "settings renderer survives narrow canvases and clamped extreme storage/slider values" {
    var s = settings_app.SettingsApp.init();
    s.wifi.setEnabled(true);
    try s.wifi.addScanResult("EdgeAP", -65, 1, .wpa3, true);
    s.bt.setEnabled(true);
    try s.bt.addDevice(1, "Headphones", .ldac, .connected);
    s.storage.sd_present = true;
    s.storage.sd_mounted = true;
    s.storage.stats_valid = true;
    s.storage.nor_total_mib = 64;
    s.storage.nor_used_mib = std.math.maxInt(u32);
    s.storage.sd_total_mib = 128;
    s.storage.sd_books_mib = 9999;
    s.display.frontlight_warm_pct = 255;
    s.display.frontlight_cool_pct = 255;
    s.power.soc_pct = 255;
    s.power.pack_mv = 12000;
    s.power.cell_delta_mv = 9999;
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

test "settings epaper_dark renders high-contrast dark background and crisp foreground across all 10 sections" {
    const sections = [_]settings_app.Section{
        .root_menu, .wifi,    .bluetooth, .display, .power,
        .storage,   .thermal, .ota,       .about,   .factory_reset,
    };

    var s = settings_app.SettingsApp.init();
    s.wifi.setEnabled(true);
    try s.wifi.addScanResultDetailed("RA8-Lab-5G", -52, -94, 42, 36, .wpa3, true);
    _ = s.wifi.connectSelected();
    s.wifi.onConnected("192.0.2.42");
    s.bt.setEnabled(true);
    try s.bt.addDeviceWithAddr(1, "020000001001", "Studio-Headphones", .ldac, .connected, -58);
    s.storage.sd_present = true;
    s.storage.sd_mounted = true;
    s.storage.stats_valid = true;
    s.storage.sd_total_mib = 65_536;
    s.storage.sd_books_mib = 2_048;
    s.storage.sd_audio_mib = 12_000;
    s.storage.sd_photos_mib = 512;
    s.storage.sd_other_mib = 1_024;
    s.storage.nor_total_mib = 64;
    s.storage.nor_used_mib = 18;
    s.handleAction(.{ .update_power = .{ .soc_pct = 78, .pack_mv = 7750, .charge_state = .discharging, .pd_watts = 25, .pd_mv = 15_000 } });
    s.handleAction(.{ .update_thermal = .{ .board_temp_dc = 310, .amp_temp_dc = 360, .epd_pmic_temp_dc = 295, .battery_temp_dc = 270, .tier = .normal } });
    s.reset.stage = .warning_prompt;

    const w: u16 = 480;
    const h: u16 = 800;
    const buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(w, .gray4) * h);
    defer std.testing.allocator.free(buf);
    var surf = ui_gfx.Surface.init(w, h, buf, .gray4);

    for (sections) |sec| {
        s.section = sec;
        s.display.dark_mode = false;
        _ = draw(&s, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
        const crc_light = surf.crc32();

        s.display.dark_mode = true;
        const st_dark = draw(&s, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_dark });
        const crc_dark = surf.crc32();

        try std.testing.expect(st_dark.dark_mode);
        try std.testing.expect(crc_light != crc_dark);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

        // Verify dark-theme contrast: dark background dominates and bright foreground ink/borders exist.
        var dark_px: usize = 0;
        var bright_px: usize = 0;
        var py: u16 = 0;
        while (py < h) : (py += 4) {
            var px: u16 = 0;
            while (px < w) : (px += 4) {
                const g = surf.getPixel(px, py).toGray4();
                if (g <= 2) dark_px += 1;
                if (g >= 12) bright_px += 1;
            }
        }
        try std.testing.expect(dark_px > bright_px);
        try std.testing.expect(bright_px >= 40);
    }
}
