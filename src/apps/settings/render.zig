//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete display-agnostic Dieter Rams / Braun Settings renderer powered by
//! `ui_gfx.RenderCtx`, baked 4-bit AA Liberation 2 fonts, semantic `Theme`
//! tokens (`epaper_light`), and single-source
//! `layout.Layout` geometry (zero `anytype`, zero raw `u4`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_app = @import("app.zig");
const device = @import("device.zig");
const interaction = @import("interaction.zig");
const layout = @import("layout.zig");
const details = @import("render_details.zig");
const wifi_bt = @import("render_wifi.zig");
const apps_manager = @import("apps_manager.zig");
const task_manager = @import("task_manager.zig");

const Rect = ui_gfx.Rect;
const Color = ui_gfx.Color;
const RenderCtx = ui_gfx.RenderCtx;
const Layout = layout.Layout;

const menu_sections = settings_app.menu_sections;
const waveform_prefs = [_]device.RefreshPreference{ .quality_gc16, .balanced_gc4, .fast_du, .ultra_a2 };

pub const BufFmt = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn writer(self: *BufFmt) ui_gfx.fmt.SliceWriter {
        return .{ .buf = &self.buf, .len = self.len };
    }

    pub noinline fn str(self: *BufFmt, s: []const u8) void {
        var w = self.writer();
        w.writeSlice(s);
        self.len = w.len;
    }

    pub noinline fn u32Dec(self: *BufFmt, val: u32) void {
        var w = self.writer();
        w.writeUint(val);
        self.len = w.len;
    }

    pub noinline fn i32Dec(self: *BufFmt, val: i32) void {
        var w = self.writer();
        w.writeInt(val);
        self.len = w.len;
    }

    pub noinline fn dec2(self: *BufFmt, val: u32) void {
        var w = self.writer();
        w.writeUintPad(val, 2, '0');
        self.len = w.len;
    }

    pub fn slice(self: *const BufFmt) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const RenderStats = struct {
    section: settings_app.Section,
};

pub const Renderer = struct {
    pub const draw = renderDraw;
};

pub const draw = renderDraw;

fn renderDraw(app: *const settings_app.SettingsApp, ctx: RenderCtx) RenderStats {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (app.section == .apps) {
        apps_manager.draw(&app.apps, ctx);
        return .{ .section = app.section };
    }
    if (app.section == .task_manager) {
        task_manager.draw(&app.tasks, ctx);
        return .{ .section = app.section };
    }
    const lo = Layout.compute(w, h);
    ctx.surf.clear(ctx.theme.bg);
    if (w == 0 or h == 0) return .{ .section = app.section };

    drawHeader(app, ctx, &lo);
    switch (app.section) {
        .root_menu => drawRootMenu(app, ctx, &lo),
        .wifi => wifi_bt.drawWifi(app, ctx, &lo),
        .bluetooth => wifi_bt.drawBluetooth(app, ctx, &lo),
        .display => drawDisplay(app, ctx, &lo),
        .power => drawPower(app, ctx, &lo),
        .storage => details.drawStorage(app, ctx, &lo),
        .thermal => details.drawThermal(app, ctx, &lo),
        .ota => details.drawOta(app, ctx, &lo),
        .about => details.drawAbout(app, ctx, &lo),
        .factory_reset => details.drawFactoryReset(app, ctx, &lo),
        .apps, .task_manager => unreachable,
    }
    return .{ .section = app.section };
}

pub noinline fn txt(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, s: []const u8, al: ui_gfx.TextAlign, fg: Color, bg: Color) void {
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(role), r, s, al, fg, bg);
}

pub noinline fn drawPillBtn(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, text: []const u8, filled: bool, bg_surface: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const rad = @min(ctx.theme.radius_pill, r.h / 2);
    const fill_c = if (filled) ctx.theme.accent else bg_surface;
    const fg_c = if (filled) ctx.theme.accent_fg else ctx.theme.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, ctx.theme.border_strong);
    txt(ctx, r.insetXY(8, 0), role, text, .center, fg_c, fill_c);
}

pub noinline fn drawStatusBadge(ctx: RenderCtx, r: Rect, text: []const u8, active: bool) void {
    if (r.w < 16 or r.h < 12) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, if (active) th.border_strong else th.border);
    if (active and r.w >= 48) {
        const isz: u16 = 14;
        ui_gfx.drawIcon(ctx.surf, .check, r.x +| 12, r.y +| (r.h -| isz) / 2, isz, th.ink, th.surface);
        txt(ctx, Rect.init(r.x +| 30, r.y, r.w -| 38, r.h), .caption, text, .left, th.ink, th.surface);
    } else {
        txt(ctx, r.insetXY(12, 0), .caption, text, .center, if (active) th.ink else th.muted, th.surface);
    }
}

pub fn ditherTone(_: RenderCtx, level: enum { soft, mid, strong }) u8 {
    return switch (level) {
        .soft => 196,
        .mid => 156,
        .strong => 76,
    };
}

pub noinline fn drawTelemetryBar(ctx: RenderCtx, r: Rect, permille: u16, dither_fill: bool, marker_pm: ?u16) void {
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
        .apps => .toc,
        .task_manager => .sliders,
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
        .display => if (app.clock.simple_mode) app.display.refresh_pref.plainLabel() else app.display.refresh_pref.label(),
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
            var sbuf: [20]u8 = undefined;
            bf.str(device.StorageInfo.formatSizeMib(app.storage.sdFreeMib(), &sbuf));
            bf.str(" free");
            break :blk bf.slice();
        },
        .thermal => blk: {
            var tbuf: [16]u8 = undefined;
            bf.str(device.ThermalTelemetry.formatOptTemp(app.thermal.peakTempDc(), app.clock.temp_fahrenheit, &tbuf));
            if (app.thermal.tier) |tier| {
                bf.str(" \xC2\xB7 ");
                bf.str(tier.label());
            }
            break :blk bf.slice();
        },
        .ota => if (app.ota.state == .up_to_date) "Up to date" else "Check",
        .about => app.about.firmware_ver,
        .factory_reset => "Reset",
        .apps => blk: {
            bf.u32Dec(@intCast(app.apps.totalInstalledCount()));
            bf.str(" installed");
            break :blk bf.slice();
        },
        .task_manager => blk: {
            if (app.tasks.task_count > 0) {
                bf.u32Dec(@intCast(app.tasks.runningTaskCount()));
                bf.str("/");
                bf.u32Dec(@intCast(app.tasks.task_count));
                bf.str(" active");
                break :blk bf.slice();
            }
            break :blk app.tasks.power.profile.shortLabel();
        },
        .root_menu => "",
    };
}

noinline fn drawHeader(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    ctx.surf.fillRect(lo.header, th.surface);
    ui_gfx.drawRule(ctx.surf, 0, lo.header.bottom() -| 1, lo.header.w, th.border_strong, false);
    const title_role: ui_gfx.FontRole = if (lo.compact) .body else .heading;

    if (app.section != .root_menu) {
        if (!lo.header_back.isEmpty()) {
            ui_gfx.chrome.drawBackPill(ctx, lo.header_back, "Back");
        }
        const show_notice_pill = app.notice.isActive() and lo.header.w >= 460;
        const sub_r = if (show_notice_pill)
            Rect.init(lo.header_sub_title.x, lo.header_sub_title.y, lo.header_sub_title.w -| 148, lo.header_sub_title.h)
        else
            lo.header_sub_title;
        txt(ctx, sub_r, title_role, app.section.title(), .left, th.ink, th.surface);
        if (show_notice_pill) {
            const badge_lbl = if (app.notice.safe_mode) "SAFE MODE" else "FAULT";
            drawPillBtn(ctx, Rect.init(lo.header.right() -| (lo.pad +| 132), 16, 132, 36), .caption, badge_lbl, true, th.surface);
        }
    } else {
        ui_gfx.drawIcon(ctx.surf, .settings, lo.pad, 20, 28, th.ink, th.surface);
        const show_notice_pill = app.notice.isActive() and lo.header.w >= 480 and !lo.header_home.isEmpty();
        const root_r = if (show_notice_pill)
            Rect.init(lo.header_root_title.x, lo.header_root_title.y, lo.header_root_title.w -| 144, lo.header_root_title.h)
        else
            lo.header_root_title;
        txt(ctx, root_r, title_role, app.section.title(), .left, th.ink, th.surface);
        if (show_notice_pill) {
            const badge_lbl = if (app.notice.safe_mode) "SAFE MODE" else "FAULT";
            drawPillBtn(ctx, Rect.init(lo.header_home.x -| 144, 16, 132, 36), .caption, badge_lbl, true, th.surface);
        }
        if (!lo.header_home.isEmpty()) {
            ui_gfx.chrome.drawBackPill(ctx, lo.header_home, "Home");
        }
    }
}

noinline fn drawRootMenu(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    for (menu_sections, 0..) |sec, i| {
        const r = lo.menu_rows[i];
        if (r.isEmpty()) continue;
        const sel = app.nav_focus_visible and (i == app.menu_index);
        const row_bg = if (sel) th.surface else th.bg;
        ui_gfx.drawCardElevated(ctx.surf, r, th.radius_card, row_bg, if (sel) th.border_strong else th.border, if (sel) th.card_elevation else 1);
        if (sel and r.w > 64 and r.h > 24) {
            ui_gfx.fillRoundedRect(ctx.surf, Rect.init(r.x +| 6, r.y +| 14, 4, r.h -| 28), 2, th.accent);
        }

        const icon_sz: u16 = if (r.h >= 72) 30 else 24;
        const icon_y: u16 = r.y +| (r.h -| icon_sz) / 2;
        var cur_x: u16 = r.x +| 18;
        switch (sec) {
            .wifi => ui_gfx.drawWifiIcon(ctx.surf, cur_x, icon_y, icon_sz, app.wifi.connectedSignalBars(), th.ink, row_bg),
            .power => ui_gfx.drawBatteryIcon(ctx.surf, cur_x, icon_y, icon_sz, @min(app.power.soc_pct orelse 0, 100), app.power.isCharging(), th.ink, row_bg),
            .display => ui_gfx.drawIcon(ctx.surf, .sun, cur_x, icon_y, icon_sz, th.ink, row_bg),
            else => ui_gfx.drawIcon(ctx.surf, sectionIcon(sec), cur_x, icon_y, icon_sz, th.ink, row_bg),
        }
        cur_x = cur_x +| icon_sz +| 16;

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

    // RA8FW-2657 & RA8FW-2539: Replace redundant read-only SYSTEM OVERVIEW card with
    // interactive Quick Preferences (Simple/Advanced Mode, Time Zone, Temp Units, Setup Guide).
    if (!lo.root_summary_card.isEmpty()) {
        const sr = lo.root_summary_card;
        ui_gfx.drawRule(ctx.surf, sr.x, lo.root_summary_label.y -| 12, sr.w, th.border, false);
        txt(ctx, lo.root_summary_label, .caption, "QUICK PREFERENCES (TAP TO TOGGLE)", .left, th.muted, th.bg);
        ui_gfx.drawCardElevated(ctx.surf, sr, th.radius_card, th.surface, th.border, 1);

        var tz_buf: [20]u8 = undefined;
        var tm_buf: [16]u8 = undefined;
        const cells = [_]struct { lbl: []const u8, val: []const u8, sub: []const u8, kind: ui_gfx.IconKind }{
            .{
                .lbl = "INTERFACE",
                .val = if (app.clock.simple_mode) "Simple" else "Advanced",
                .sub = if (app.clock.volume_0_100) "Vol 0-100" else "Vol dB",
                .kind = .sliders,
            },
            .{
                .lbl = "TIME ZONE",
                .val = app.clock.formatTimezone(&tz_buf),
                .sub = app.clock.formatTimeShort(&tm_buf),
                .kind = .clock,
            },
            .{
                .lbl = "UNITS",
                .val = if (app.clock.temp_fahrenheit) "Fahrenheit" else "Celsius",
                .sub = if (app.clock.clock_24h) "24-hour clock" else "12-hour clock",
                .kind = .thermal,
            },
            .{
                .lbl = "SETUP & HELP",
                .val = "Wizard",
                .sub = "First-time guide",
                .kind = .info,
            },
        };
        for (cells, 0..) |cell, idx| {
            const cr = lo.root_summary_cells[idx];
            if (idx > 0) ctx.surf.vline(cr.x, cr.y +| 20, cr.h -| 40, th.border);
            ui_gfx.drawIcon(ctx.surf, cell.kind, cr.x +| 16, cr.y +| 16, 26, th.ink, th.surface);
            txt(ctx, Rect.init(cr.x +| 48, cr.y +| 16, cr.w -| 60, 26), .caption, cell.lbl, .left, th.muted, th.surface);
            txt(ctx, Rect.init(cr.x +| 16, cr.y +| 54, cr.w -| 32, 42), .heading, cell.val, .left, th.ink, th.surface);
            txt(ctx, Rect.init(cr.x +| 16, cr.y +| 104, cr.w -| 32, 26), .caption, cell.sub, .left, th.muted, th.surface);
        }

        if (app.notice.isActive() and lo.viewport.h >= sr.bottom() +| 56) {
            const br = Rect.init(lo.pad, sr.bottom() +| 12, lo.viewport.w -| (lo.pad * 2), 48).clamp(lo.viewport.w, lo.viewport.h);
            ui_gfx.chrome.drawDangerBanner(ctx, br, if (app.notice.safe_mode) "SAFE MODE ACTIVE" else "SYSTEM FAULT NOTICE", app.notice.reason());
        }
    }
}

fn drawWaveformSwatchPreview(ctx: RenderCtx, r: Rect, pref: device.RefreshPreference) void {
    if (r.w < 16 or r.h < 16) return;
    const th = ctx.theme;
    switch (pref) {
        .quality_gc16 => ui_gfx.drawGradientBand(ctx.surf, r, 16, 244, false),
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

noinline fn drawDisplay(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const fl = lo.disp_fl_card;
    ui_gfx.drawCardElevated(ctx.surf, fl, th.radius_card, th.surface, th.border, 1);

    // Unified Frontlight Sliders matching QuickShade & Reader Settings: Warm (.warmth) & Bright (.sun)
    const warm = @min(app.display.frontlight_warm_pct, 100);
    var wbf: BufFmt = .{};
    wbf.u32Dec(warm);
    wbf.str("%");
    const ws = lo.disp_warm_slider;
    ui_gfx.drawIcon(ctx.surf, .warmth, ws.x, fl.y +| 12, 28, th.ink, th.surface);
    txt(ctx, Rect.init(ws.x +| 38, fl.y +| 10, ws.w -| 130, 32), .body, "Warm", .left, th.ink, th.surface);
    txt(ctx, Rect.init(ws.right() -| 90, fl.y +| 10, 90, 32), .body, wbf.slice(), .right, th.ink, th.surface);
    ui_gfx.drawSlider(ctx.surf, ws, warm, th.accent, th.surface, th.track);

    ui_gfx.drawRule(ctx.surf, ws.x, fl.y +| 98, ws.w, th.border, false);

    const bright = @min(app.display.frontlight_cool_pct, 100);
    var cbf: BufFmt = .{};
    cbf.u32Dec(bright);
    cbf.str("%");
    const cs = lo.disp_cool_slider;
    ui_gfx.drawIcon(ctx.surf, .sun, cs.x, fl.y +| 112, 28, th.ink, th.surface);
    txt(ctx, Rect.init(cs.x +| 38, fl.y +| 110, cs.w -| 130, 32), .body, "Bright", .left, th.ink, th.surface);
    txt(ctx, Rect.init(cs.right() -| 90, fl.y +| 110, 90, 32), .body, cbf.slice(), .right, th.ink, th.surface);
    ui_gfx.drawSlider(ctx.surf, cs, bright, th.accent, th.surface, th.track);

    // Refresh Waveform cycle row
    const rr = lo.disp_refresh_row;
    ui_gfx.drawIcon(ctx.surf, .sliders, rr.x, rr.y +| 10, 28, th.ink, th.bg);
    const ref_lbl_w = if (!lo.disp_refresh_pill.isEmpty()) lo.disp_refresh_pill.x -| (rr.x +| 46) else rr.w -| 40;
    txt(ctx, Rect.init(rr.x +| 38, rr.y, ref_lbl_w, rr.h), .body, "Refresh Waveform", .left, th.ink, th.bg);
    if (!lo.disp_refresh_pill.isEmpty()) drawPillBtn(ctx, lo.disp_refresh_pill, .body, app.display.refresh_pref.label(), true, th.bg);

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

    // Interactive Refresh, Sleep, Theme, Rotation, and Panel Tuning Card (`RA8FW-2390`/`2559`/`2380`/`2533`)
    if (!lo.disp_spec_card.isEmpty()) {
        const sp = lo.disp_spec_card;
        const inner = sp.insetXY(24, 20);
        const hw = inner.w / 2;
        ui_gfx.drawCardElevated(ctx.surf, sp, th.radius_card, th.surface, th.border, th.card_elevation);
        txt(ctx, Rect.init(inner.x, inner.y, hw, 22), .caption, "REFRESH, SLEEP & DISPLAY CONTROLS", .left, th.muted, th.surface);
        var clk_buf: [48]u8 = undefined;
        txt(ctx, Rect.init(inner.x +| hw, inner.y, hw, 22), .caption, app.clock.formatDateTime(&clk_buf), .right, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x, inner.y +| 24, inner.w, 34), .body, "1072 x 1448 \xC2\xB7 300 PPI \xC2\xB7 16-Gray E-Ink", .left, th.ink, th.surface);
        ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 64, inner.w, th.border, false);

        const dctrl = interaction.displayControlsRects(lo);
        var gbf: BufFmt = .{};
        gbf.u32Dec(app.display.gc16_cadence_pages);
        gbf.str(" pages");
        _ = ui_gfx.chrome.drawStepperRow(ctx, dctrl.gc16_row, if (app.clock.simple_mode) "Full Refresh Every" else "GC16 Anti-Ghost Cadence", gbf.slice());

        var sbuf: [20]u8 = undefined;
        const sleep_str = device.DisplaySettings.formatSleepTimeout(app.display.sleep_timeout_s, &sbuf);
        _ = ui_gfx.chrome.drawStepperRow(ctx, dctrl.sleep_row, "Auto-Sleep Timeout", sleep_str);

        if (!dctrl.pills_row1[0].isEmpty()) {
            var rot_bf: BufFmt = .{};
            rot_bf.str("Rotate: ");
            rot_bf.u32Dec(app.display.rotation_deg);
            rot_bf.str(" deg");
            drawPillBtn(ctx, dctrl.pills_row1[0], .caption, app.display.theme_preset.shortLabel(), app.display.theme_preset.isDark(), th.surface);
            drawPillBtn(ctx, dctrl.pills_row1[1], .caption, rot_bf.slice(), app.display.rotation_deg != 0, th.surface);
            drawPillBtn(ctx, dctrl.pills_row1[2], .caption, if (app.display.rotation_locked) "Rot Locked" else "Auto Rotate", app.display.rotation_locked, th.surface);
            drawPillBtn(ctx, dctrl.pills_row1[3], .caption, app.display.sleepModeLabel(), false, th.surface);
        }
        if (!dctrl.pills_row2[0].isEmpty()) {
            var vbf: BufFmt = .{};
            vbf.str("VCOM ");
            vbf.i32Dec(app.display.vcom_mv);
            vbf.str("mV");
            var gm_bf: BufFmt = .{};
            gm_bf.str("Gamma: ");
            gm_bf.str(app.display.gammaLabel());
            drawPillBtn(ctx, dctrl.pills_row2[0], .caption, if (app.display.frontlight_enabled) "Light: On" else "Light: Off", app.display.frontlight_enabled, th.surface);
            drawPillBtn(ctx, dctrl.pills_row2[1], .caption, if (app.display.auto_frontlight) "Auto Light" else "Manual Light", app.display.auto_frontlight, th.surface);
            drawPillBtn(ctx, dctrl.pills_row2[2], .caption, vbf.slice(), false, th.surface);
            drawPillBtn(ctx, dctrl.pills_row2[3], .caption, gm_bf.slice(), false, th.surface);
        }
    }
}

noinline fn drawPower(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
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
    const soc_str = soc_bf.slice();
    const soc_w: u16 = @min(@max(ui_gfx.measureText(ctx.font(.display), soc_str) +| 4, 60), 140);
    txt(ctx, Rect.init(hc.x +| 80, hc.y +| 12, soc_w, 48), .display, soc_str, .left, th.ink, th.surface);

    if (hc.w > 460) {
        var mv_bf: BufFmt = .{};
        var pw_buf: [24]u8 = undefined;
        const pwr_str = device.PowerStatus.formatDirectionalPower(app.power.packPowerMw(), &pw_buf);
        if (app.power.pack_mv) |mv| {
            mv_bf.u32Dec(mv);
            mv_bf.str(" mV \xC2\xB7 ");
        }
        mv_bf.str(pwr_str);
        const mv_x: u16 = hc.x +| 80 +| soc_w +| 18;
        const pill_x: u16 = hc.right() -| 228;
        if (pill_x > mv_x + 24) {
            txt(ctx, Rect.init(mv_x, hc.y +| 24, pill_x -| (mv_x +| 12), 32), .body, mv_bf.slice(), .left, th.muted, th.surface);
        }
        const cs_lbl = if (app.power.battery_bypass_active)
            "PD Bypass"
        else if (app.power.charge_state) |cs|
            cs.label()
        else
            "--";
        drawPillBtn(ctx, Rect.init(pill_x, hc.y +| 18, 208, 38), .caption, cs_lbl, charging or app.power.battery_bypass_active, th.surface);
    }

    const sb = lo.power_soc_bar;
    const soc_pm: u16 = if (app.power.soc_pct) |soc| @as(u16, @min(soc, 100)) * 10 else 0;
    const lim_marker: ?u16 = if (app.power.charge_limit_80_pct) 800 else null;
    drawTelemetryBar(ctx, sb, soc_pm, false, lim_marker);
    if (app.power.charge_limit_80_pct and sb.w > 220) {
        const tick_x: u16 = sb.x +| 1 +| @as(u16, @intCast((@as(u32, sb.w -| 2) * 800) / 1000)) -| 24;
        txt(ctx, Rect.init(tick_x, sb.bottom() +| 5, 48, 20), .caption, "80%", .center, th.muted, th.surface);
    }

    var pd_bf: BufFmt = .{};
    const pd_active = (app.power.pd_watts orelse 0) >= 20;
    if (!pd_active and app.power.usb_vbus_present) {
        pd_bf.str("USB 5V (Non-PD - Portable Only)");
    } else {
        pd_bf.str("USB-C PD: ");
    }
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
    const thermal_locked = app.thermal.tier == .hot_disable_desktop_amp or app.thermal.tier == .critical_shutdown;
    const hv_ready = !thermal_locked and app.power.desktop_amp_capable;
    drawPillBtn(ctx, Rect.init(sb.x, hc.y +| 144, @min(300, sb.w), 38), .caption, pd_bf.slice(), pd_active, th.surface);
    if (sb.w > 620) {
        const hv_lbl = if (thermal_locked)
            "HV AMP: THERMAL LOCK"
        else if (hv_ready)
            "HV AMP +/-12V READY"
        else if (app.power.pd_watts != null)
            "HV AMP: NEEDS 20W PD"
        else
            "HV AMP: LOCKED";
        drawPillBtn(ctx, Rect.init(sb.right() -| 300, hc.y +| 144, 300, 38), .caption, hv_lbl, hv_ready, th.surface);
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
        drawTelemetryBar(ctx, Rect.init(inner.x, inner.y +| 170, inner.w, 22), h_pm, false, null);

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
            const dbar = Rect.init(inner.x, inner.y +| 254, inner.w, 22);
            drawTelemetryBar(ctx, dbar, d_pm, false, 300);
            if (dbar.w > 220) {
                const tx: u16 = dbar.x +| 1 +| @as(u16, @intCast((@as(u32, dbar.w -| 2) * 300) / 1000)) -| 32;
                txt(ctx, Rect.init(tx, dbar.bottom() +| 5, 64, 18), .caption, "30 mV", .center, th.muted, th.surface);
            }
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
            const time_min = if (charging) app.power.time_to_full_min else app.power.time_to_empty_min;
            if (time_min) |tm| {
                rt_bf.u32Dec(tm / 60);
                rt_bf.str("h ");
                rt_bf.u32Dec(tm % 60);
                rt_bf.str("m");
            } else {
                rt_bf.str(if (charging) "Charging" else "--");
            }
            const rt_lbl = if (charging) "TIME TO FULL" else "ESTIMATED RUNTIME";
            txt(ctx, Rect.init(inner.x, inner.y +| 324, hw, 24), .caption, "CHARGE CYCLES", .left, th.muted, th.surface);
            txt(ctx, Rect.init(inner.x, inner.y +| 352, hw, 36), .heading, cy_bf.slice(), .left, th.ink, th.surface);
            txt(ctx, Rect.init(inner.x +| hw, inner.y +| 324, hw, 24), .caption, rt_lbl, .right, th.muted, th.surface);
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
            ui_gfx.drawArcGauge(ctx.surf, @as(i32, ac.x) + 66, @as(i32, ac.y) + 72, 42, 8, -135, 270, pd_pm, th.accent, th.track, th.bg);
            txt(ctx, Rect.init(ac.x +| 28, ac.y +| 50, 76, 24), .caption, wbf.slice(), .center, th.ink, th.bg);
            txt(ctx, Rect.init(ac.x +| 28, ac.y +| 74, 76, 18), .caption, "PD", .center, th.muted, th.bg);

            const amp_ready = !thermal_locked and app.power.desktop_amp_capable;
            txt(ctx, Rect.init(ac.x +| 132, ac.y +| 20, ac.w -| 148, 34), .body, "Desktop Amp (+/-12V)", .left, th.ink, th.bg);
            const amp_sub = if (thermal_locked)
                "Locked (Thermal Limit Active)"
            else if (amp_ready)
                "USB-C PD Ready (>= 20W)"
            else if (app.power.pd_watts != null)
                "Portable Mode (Needs 20W PD)"
            else
                "Locked (Awaiting PD telemetry)";
            txt(ctx, Rect.init(ac.x +| 132, ac.y +| 58, ac.w -| 148, 28), .body, amp_sub, .left, th.muted, th.bg);
            txt(ctx, Rect.init(ac.x +| 132, ac.y +| 94, ac.w -| 148, 24), .caption, "Continuous pack limit: 3.0 A", .left, th.muted, th.bg);
        }
    }
}

test "settings renderer draws distinct framebuffers across all 12 sections and full/compact E-Ink" {
    const sections = [_]settings_app.Section{
        .root_menu, .wifi, .bluetooth, .display,       .power, .storage,
        .thermal,   .ota,  .about,     .factory_reset, .apps,  .task_manager,
    };

    var s = settings_app.SettingsApp.init();

    // 1. Gray4 E-Ink (1072x1408): unpolled honest defaults vs live telemetry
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

    s.handleAction(.{ .open_section = .display });
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_display_gc16 = g4_surf.crc32();
    s.handleAction(.{ .display_set_refresh = .ultra_a2 });
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_display_a2 = g4_surf.crc32();

    s.handleAction(.{ .open_section = .power });
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_power = g4_surf.crc32();

    s.handleAction(.{ .open_section = .apps });
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_apps = g4_surf.crc32();

    s.handleAction(.{ .open_section = .task_manager });
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_tasks = g4_surf.crc32();

    s.handleAction(.{ .open_section = .factory_reset });
    s.handleAction(.factory_reset_begin);
    _ = draw(&s, .{ .surf = &g4_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_reset = g4_surf.crc32();

    try std.testing.expectEqual(@as(u32, 0), g4_surf.oob_writes);
    try std.testing.expect(crc_display_gc16 != crc_display_a2);
    try std.testing.expect(crc_root_light != crc_power);
    try std.testing.expect(crc_power != crc_reset);
    try std.testing.expect(crc_apps != crc_tasks);

    // 2. Compact 480x800 gray4 E-Ink (epaper_light) across all 12 sections
    const cmp_buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(480, .gray4) * 800);
    defer std.testing.allocator.free(cmp_buf);
    var cmp_surf = ui_gfx.Surface.init(480, 800, cmp_buf, .gray4);
    for (sections) |sec| {
        s.section = sec;
        _ = draw(&s, .{ .surf = &cmp_surf, .theme = &ui_gfx.Theme.epaper_light });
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
        .root_menu, .wifi, .bluetooth, .display,       .power, .storage,
        .thermal,   .ota,  .about,     .factory_reset, .apps,  .task_manager,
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
        _ = draw(&s, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}

test "settings epaper_light renders high-contrast light paper and crisp ink across all 12 sections" {
    const sections = [_]settings_app.Section{
        .root_menu, .wifi, .bluetooth, .display,       .power, .storage,
        .thermal,   .ota,  .about,     .factory_reset, .apps,  .task_manager,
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
        const st = draw(&s, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
        try std.testing.expectEqual(sec, st.section);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

        // Verify light-theme contrast: bright paper background dominates and crisp ink/borders exist.
        var dark_px: usize = 0;
        var bright_px: usize = 0;
        var py: u16 = 0;
        while (py < h) : (py += 4) {
            var px: u16 = 0;
            while (px < w) : (px += 4) {
                const g = surf.getPixel(px, py).toGray4();
                if (g <= 3) dark_px += 1;
                if (g >= 12) bright_px += 1;
            }
        }
        try std.testing.expect(bright_px > dark_px);
        try std.testing.expect(dark_px >= 40);
    }
}

test "settings renderer draws Wi-Fi keyboard overlay, pagination, Safe Mode banner, and About Controls Legend with 0 OOB" {
    var s = settings_app.SettingsApp.init();
    s.wifi.setEnabled(true);
    for (0..@import("connectivity.zig").max_wifi_aps) |i| {
        var nb: [24]u8 = undefined;
        const ssid = @import("text.zig").print(&nb, "Network-{d}", .{i + 1});
        try s.wifi.addScanResult(ssid, @as(i8, -48) - @as(i8, @intCast(i * 2)), 6, if (i % 2 == 0) .wpa3 else .open, i == 0);
    }
    s.about.uptime_s = 90_061;
    s.clock = .{ .year = 2026, .month = 12, .day = 30, .hour = 15, .minute = 45, .tz_offset_min = -300, .rtc_synced = true };

    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 1072, .h = 1408 },
        .{ .w = 480, .h = 800 },
    };
    for (viewports) |vp| {
        const buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(vp.w, .gray4) * vp.h);
        defer std.testing.allocator.free(buf);
        var surf = ui_gfx.Surface.init(vp.w, vp.h, buf, .gray4);
        const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

        // Wi-Fi page 1 vs page 2 vs keyboard overlay
        s.section = .wifi;
        s.wifi.scroll_offset = 0;
        s.wifi_kb_open = false;
        _ = draw(&s, ctx);
        const crc_p1 = surf.crc32();

        s.wifi.scroll_offset = 5;
        _ = draw(&s, ctx);
        const crc_p2 = surf.crc32();
        try std.testing.expect(crc_p1 != crc_p2);

        s.openWifiPassphraseKeyboard();
        s.wifi_kb_error = "Passphrase must be 8-63 characters";
        _ = draw(&s, ctx);
        const crc_kb = surf.crc32();
        try std.testing.expect(crc_p2 != crc_kb);
        s.closeWifiPassphraseKeyboard();

        // Root menu & About with vs without Safe Mode notice
        s.section = .root_menu;
        s.clearSystemNotice();
        _ = draw(&s, ctx);
        const crc_root_clean = surf.crc32();
        s.notice.safe_mode = true;
        s.notice.setReason("Watchdog fault");
        _ = draw(&s, ctx);
        const crc_root_notice = surf.crc32();
        try std.testing.expect(crc_root_clean != crc_root_notice);

        s.section = .about;
        _ = draw(&s, ctx);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}
