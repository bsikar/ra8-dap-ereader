//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 16-gray E-Paper renderer for the first-party Settings app.
//! Dieter Rams / Braun industrial monochrome design system using Stage 4A
//! proportional 8x14 typography, ordered 4x4 Bayer dithering, elevated cards,
//! waveform swatch cards, telemetry gauge bars, and full Eclipse Dark Mode.

const std = @import("std");
const canvas4 = @import("canvas4");
const settings_app = @import("app.zig");
const device = @import("device.zig");

const menu_sections = [_]settings_app.Section{
    .wifi, .bluetooth, .display, .power, .storage, .thermal, .ota, .about, .factory_reset,
};
const waveform_prefs = [_]device.RefreshPreference{ .quality_gc16, .balanced_gc4, .fast_du, .ultra_a2 };

const FONT_HERO = canvas4.FontStyle{ .scale = 3, .bold = true, .aa = true };
const FONT_TITLE = canvas4.FontStyle{ .scale = 2, .bold = true, .aa = true };
const FONT_BODY = canvas4.FontStyle{ .scale = 2, .bold = false, .aa = true };
const FONT_META = canvas4.FontStyle{ .scale = 1, .bold = true, .aa = false, .tracking = 1 };
const FONT_SMALL = canvas4.FontStyle{ .scale = 1, .bold = false, .aa = false };

const Theme = struct {
    dark: bool,
    bg: u4,
    surface: u4,
    fg: u4,
    muted: u4,
    border: u4,
    border_strong: u4,
    track: u4,
    dither_soft: u8,
    dither_mid: u8,
    dither_strong: u8,

    fn init(dark: bool) Theme {
        return if (dark) .{
            .dark = true,
            .bg = canvas4.BLACK,
            .surface = canvas4.INK_SOFT,
            .fg = canvas4.WHITE,
            .muted = canvas4.SILVER,
            .border = canvas4.MID_GRAY,
            .border_strong = canvas4.WHITE,
            .track = canvas4.DARK_GRAY,
            .dither_soft = 40,
            .dither_mid = 104,
            .dither_strong = 184,
        } else .{
            .dark = false,
            .bg = canvas4.WHITE,
            .surface = canvas4.PAPER_WARM,
            .fg = canvas4.BLACK,
            .muted = canvas4.SLATE,
            .border = canvas4.SILVER,
            .border_strong = canvas4.BLACK,
            .track = canvas4.PAPER_TINT,
            .dither_soft = 232,
            .dither_mid = 168,
            .dither_strong = 76,
        };
    }
};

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

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const settings_app.SettingsApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            const th = Theme.init(app.display.dark_mode);
            canvas.clear(th.bg);
            drawHeader(app, canvas, w, th);
            switch (app.section) {
                .root_menu => drawRootMenu(app, canvas, w, h, th),
                .wifi => drawWifi(app, canvas, w, th),
                .bluetooth => drawBluetooth(app, canvas, w, th),
                .display => drawDisplay(app, canvas, w, th),
                .power => drawPower(app, canvas, w, th),
                .storage => drawStorage(app, canvas, w, th),
                .thermal => drawThermal(app, canvas, w, th),
                .ota => drawOta(app, canvas, w, th),
                .about => drawAbout(app, canvas, w, th),
                .factory_reset => drawFactoryReset(app, canvas, w, h, th),
            }
            return .{ .section = app.section, .dark_mode = th.dark };
        }

        fn txt(c: *Os.Canvas, x: u16, y: u16, w: u16, h: u16, s: []const u8, al: canvas4.TextAlign, fg: u4, bg: u4, st: canvas4.FontStyle) void {
            canvas4.drawTextAligned(c, .{ .x = x, .y = y, .w = w, .h = h }, s, al, fg, bg, st);
        }

        fn drawPropPill(c: *Os.Canvas, x: u16, y: u16, w: u16, h: u16, text: []const u8, filled: bool, fg: u4, bg: u4, st: canvas4.FontStyle) void {
            if (w < 8 or h < 8) return;
            const fc = if (filled) fg else bg;
            canvas4.fillRoundedRect(c, x, y, w, h, h / 2, fc);
            if (!filled) canvas4.strokeRoundedRect(c, x, y, w, h, h / 2, 2, fg);
            txt(c, x +| 10, y, w -| 20, h, text, .center, if (filled) bg else fg, fc, st);
        }

        fn drawTelemetryBar(c: *Os.Canvas, x: u16, y: u16, w: u16, h: u16, permille: u16, th: Theme, dither_fill: bool, marker_pm: ?u16) void {
            if (w < 12 or h < 8) return;
            const rad = h / 2;
            canvas4.fillRoundedRect(c, x, y, w, h, rad, th.track);
            const iw = w -| 2;
            const clamped: u16 = @min(permille, 1000);
            const fw: u16 = @intCast((@as(u32, iw) * clamped) / 1000);
            if (fw > 0 and h > 2) {
                if (dither_fill) {
                    canvas4.fillRoundedRectDither(c, x +| 1, y +| 1, fw, h -| 2, (h -| 2) / 2, th.dither_strong);
                } else {
                    canvas4.fillRoundedRect(c, x +| 1, y +| 1, fw, h -| 2, (h -| 2) / 2, th.fg);
                }
            }
            canvas4.strokeRoundedRect(c, x, y, w, h, rad, 1, th.border_strong);
            if (marker_pm) |mp| {
                const mx: u16 = x +| 1 +| @as(u16, @intCast((@as(u32, iw) * @min(mp, 1000)) / 1000));
                c.fillRect(.{ .x = mx, .y = y +| 2, .w = 2, .h = h -| 4 }, if (clamped >= mp) th.bg else th.fg);
                c.fillRect(.{ .x = mx, .y = y +| h, .w = 2, .h = 5 }, th.muted);
            }
        }

        fn sectionIndex(sec: settings_app.Section) usize {
            for (menu_sections, 0..) |m, idx| if (m == sec) return idx + 1;
            return 0;
        }

        fn drawHeader(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, th: Theme) void {
            c.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 68 }, th.surface);
            canvas4.drawRule(c, 0, 67, w, th.border_strong, false);

            if (app.section != .root_menu) {
                // Exact interaction.zig header back hitbox: x=16..152, y=12..56
                canvas4.fillRoundedRect(c, 16, 12, 136, 44, 22, th.bg);
                canvas4.strokeRoundedRect(c, 16, 12, 136, 44, 22, 2, th.fg);
                canvas4.drawIcon(c, .back, 28, 22, 24, th.fg, th.bg);
                txt(c, 52, 12, 90, 44, "BACK", .center, th.fg, th.bg, FONT_TITLE);
                const title_w: u16 = if (w > 640) w -| 360 else w -| 192;
                txt(c, 172, 12, title_w, 44, app.section.title(), .left, th.fg, th.surface, FONT_TITLE);
                if (w > 640) {
                    var bf: BufFmt = .{};
                    bf.str("SEC ");
                    bf.dec2(@intCast(sectionIndex(app.section)));
                    drawPropPill(c, w -| 156, 18, 128, 32, bf.slice(), false, th.muted, th.surface, FONT_META);
                }
            } else {
                canvas4.drawIcon(c, .settings, 26, 20, 28, th.fg, th.surface);
                txt(c, 66, 12, w -| 280, 44, app.section.title(), .left, th.fg, th.surface, FONT_TITLE);
                if (w > 340) {
                    const px: u16 = w -| 212;
                    canvas4.fillRoundedRect(c, px, 16, 184, 36, 18, th.bg);
                    canvas4.strokeRoundedRect(c, px, 16, 184, 36, 18, 2, th.fg);
                    canvas4.drawIcon(c, if (th.dark) .moon else .sun, px +| 12, 22, 24, th.fg, th.bg);
                    txt(c, px +| 40, 16, 132, 36, if (th.dark) "DARK MODE" else "E-PAPER", .center, th.fg, th.bg, FONT_META);
                }
            }
        }

        fn sectionIcon(sec: settings_app.Section) canvas4.IconKind {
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

        fn drawRootMenu(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, h: u16, th: Theme) void {
            for (menu_sections, 0..) |sec, i| {
                // Exact interaction.zig row hitbox: y = 84 + i * 96, x = 24..w-24
                const y: u16 = @intCast(84 + i * 96);
                const sel = (i == app.menu_index);
                const row_bg = if (sel) th.surface else th.bg;
                canvas4.drawCardElevated(c, 24, y, w -| 48, 82, 14, row_bg, if (sel) th.fg else th.border, if (sel) 2 else 1);
                if (sel and w > 64) canvas4.fillRoundedRect(c, 30, y +| 18, 4, 46, 2, th.fg);

                var nbf: BufFmt = .{};
                nbf.dec2(@intCast(i + 1));
                if (w > 120) txt(c, 40, y, 30, 82, nbf.slice(), .center, th.muted, row_bg, FONT_META);

                switch (sec) {
                    .wifi => canvas4.drawWifiIcon(c, 78, y +| 25, 32, if (app.wifi.enabled) 3 else 0, th.fg, row_bg),
                    .power => canvas4.drawBatteryIcon(c, 78, y +| 25, 32, @min(app.power.soc_pct, 100), app.power.charge_state.isCharging(), th.fg, row_bg),
                    .display => canvas4.drawIcon(c, if (app.display.dark_mode) .moon else .sun, 78, y +| 25, 32, th.fg, row_bg),
                    else => canvas4.drawIcon(c, sectionIcon(sec), 78, y +| 25, 32, th.fg, row_bg),
                }

                const title_w: u16 = if (w > 520) w -| 500 else w -| 164;
                txt(c, 126, y, title_w, 82, sec.title(), .left, th.fg, row_bg, FONT_TITLE);

                var vbf: BufFmt = .{};
                const val = sectionValue(app, sec, &vbf);
                if (w > 520 and val.len > 0) txt(c, w -| 412, y, 340, 82, val, .right, th.muted, row_bg, FONT_BODY);
                if (w > 96) canvas4.drawChevron(c, w -| 60, y +| 33, 16, .right, if (sel) th.fg else th.muted);
            }

            // Rams / Braun Device Summary Strip in open lower canvas (y=964..1360)
            if (h >= 1140 and w >= 560) {
                canvas4.drawRule(c, 24, 956, w -| 48, th.border, false);
                txt(c, 28, 968, w -| 56, 22, "SYSTEM TELEMETRY SNAPSHOT", .left, th.muted, th.bg, FONT_META);
                const sy: u16 = 998;
                const sh: u16 = 148;
                const sw: u16 = w -| 48;
                canvas4.drawCardElevated(c, 24, sy, sw, sh, 16, th.surface, th.border, 1);

                const cw: u16 = sw / 4;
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
                const cells = [_]struct { lbl: []const u8, val: []const u8, sub: []const u8, kind: canvas4.IconKind }{
                    .{ .lbl = "2S POWER", .val = b0.slice(), .sub = b1.slice(), .kind = .battery },
                    .{ .lbl = "WAVEFORM", .val = app.display.refresh_pref.shortCode(), .sub = if (app.display.dark_mode) "Eclipse Dark" else "Paper Light", .kind = if (app.display.dark_mode) .moon else .sun },
                    .{ .lbl = "PEAK TEMP", .val = device.ThermalTelemetry.formatTempC(app.thermal.peakTempDc(), &b2), .sub = app.thermal.tier.label(), .kind = .thermal },
                    .{ .lbl = "FIRMWARE", .val = app.about.firmware_ver, .sub = if (app.about.active_slot == .bank_a) "Active Bank A" else "Active Bank B", .kind = .info },
                };

                for (cells, 0..) |cell, idx| {
                    const cx: u16 = 24 +| @as(u16, @intCast(idx)) *| cw;
                    if (idx > 0) c.fillRect(.{ .x = cx, .y = sy +| 20, .w = 1, .h = sh -| 40 }, th.border);
                    if (idx == 0) {
                        canvas4.drawBatteryIcon(c, cx +| 18, sy +| 18, 26, soc, app.power.charge_state.isCharging(), th.fg, th.surface);
                    } else {
                        canvas4.drawIcon(c, cell.kind, cx +| 18, sy +| 18, 26, th.fg, th.surface);
                    }
                    txt(c, cx +| 50, sy +| 20, cw -| 62, 24, cell.lbl, .left, th.muted, th.surface, FONT_META);
                    txt(c, cx +| 18, sy +| 58, cw -| 36, 38, cell.val, .left, th.fg, th.surface, FONT_TITLE);
                    txt(c, cx +| 18, sy +| 104, cw -| 36, 26, cell.sub, .left, th.muted, th.surface, FONT_SMALL);
                }

                if (h >= 1260) {
                    const hw: u16 = (w -| 56) / 2;
                    canvas4.drawRule(c, 24, 1178, w -| 48, th.border, true);
                    txt(c, 28, 1196, hw, 24, "ED060KHE 1072x1448 \xC2\xB7 300 PPI \xC2\xB7 16-GRAY", .left, th.muted, th.bg, FONT_META);
                    txt(c, 28 +| hw, 1196, hw, 24, "RA8P1 \xC2\xB7 2S LIPO \xC2\xB7 OCTAL NOR 64M", .right, th.muted, th.bg, FONT_META);
                }
            }
        }

        fn drawWifi(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, th: Theme) void {
            // Top radio toggle card (exact hitbox: hitToggle(88), tested (960, 105))
            canvas4.drawCardElevated(c, 24, 82, w -| 48, 68, 14, th.surface, th.border, 1);
            canvas4.drawWifiIcon(c, 40, 100, 32, if (app.wifi.enabled) 3 else 0, th.fg, th.surface);
            txt(c, 84, 82, w -| 240, 68, "Wi-Fi Radio (ESP32-C6)", .left, th.fg, th.surface, FONT_TITLE);
            canvas4.drawToggle(c, w -| 136, 94, app.wifi.enabled, th.fg, th.surface);

            canvas4.drawCardElevated(c, 24, 166, w -| 48, 56, 12, th.bg, th.border, 0);
            const st_lbl = switch (app.wifi.state) {
                .off => "RADIO OFF",
                .disconnected => "DISCONNECTED",
                .scanning => "SCANNING...",
                .connecting => "CONNECTING...",
                .connected => "CONNECTED",
                .auth_failed => "AUTH FAILED",
            };
            drawPropPill(c, 38, 178, 176, 32, st_lbl, app.wifi.state == .connected, th.fg, th.bg, FONT_META);
            if (app.wifi.state == .connected and w > 480) {
                var ibf: BufFmt = .{};
                ibf.str(app.wifi.connectedSsid());
                ibf.str("  \xC2\xB7  ");
                ibf.str(app.wifi.ipv4());
                txt(c, 228, 166, w -| 266, 56, ibf.slice(), .right, th.muted, th.bg, FONT_BODY);
            }
            canvas4.drawRule(c, 24, 234, w -| 48, th.border, false);

            var i: usize = 0;
            while (i < app.wifi.ap_count) : (i += 1) {
                // Exact interaction.zig AP row hitbox: y = 248 + i * 80
                const y: u16 = @intCast(248 + i * 80);
                const ap = &app.wifi.aps[i];
                const sel = (i == app.wifi.selected_index);
                const row_bg = if (sel) th.surface else th.bg;
                canvas4.drawCardElevated(c, 24, y, w -| 48, 68, 12, row_bg, if (sel) th.fg else th.border, if (sel) 2 else 1);
                canvas4.drawWifiIcon(c, 40, y +| 18, 32, @min(ap.signalBars(), 3), th.fg, row_bg);
                txt(c, 84, y +| 6, w -| 360, 34, ap.ssid(), .left, th.fg, row_bg, FONT_TITLE);
                var rbf: BufFmt = .{};
                rbf.str("CH ");
                rbf.u32Dec(ap.channel);
                rbf.str(" \xC2\xB7 ");
                rbf.i32Dec(ap.rssi_dbm);
                rbf.str(" dBm");
                if (ap.saved) rbf.str(" \xC2\xB7 Saved");
                txt(c, 84, y +| 40, w -| 360, 22, rbf.slice(), .left, th.muted, row_bg, FONT_SMALL);
                if (w > 300) drawPropPill(c, w -| 196, y +| 18, 152, 32, ap.security.label(), sel, th.fg, row_bg, FONT_META);
            }
        }

        fn drawBluetooth(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, th: Theme) void {
            // Top radio toggle card (exact hitbox: hitToggle(88))
            canvas4.drawCardElevated(c, 24, 82, w -| 48, 68, 14, th.surface, th.border, 1);
            canvas4.drawIcon(c, .bluetooth, 40, 100, 32, th.fg, th.surface);
            txt(c, 84, 82, w -| 240, 68, "Bluetooth Audio (LDAC / aptX)", .left, th.fg, th.surface, FONT_TITLE);
            canvas4.drawToggle(c, w -| 136, 94, app.bt.enabled, th.fg, th.surface);

            // Aligned with interaction.zig: y >= 172, pitch 84
            var i: usize = 0;
            while (i < app.bt.device_count) : (i += 1) {
                const y: u16 = @intCast(176 + i * 84);
                const dev = &app.bt.devices[i];
                const conn = (dev.state == .connected);
                const row_bg = if (conn) th.surface else th.bg;
                canvas4.drawCardElevated(c, 24, y, w -| 48, 74, 12, row_bg, if (conn) th.fg else th.border, if (conn) 2 else 1);
                canvas4.drawIcon(c, .bluetooth, 40, y +| 21, 30, th.fg, row_bg);
                txt(c, 82, y +| 8, w -| 360, 34, dev.name(), .left, th.fg, row_bg, FONT_TITLE);
                var cbf: BufFmt = .{};
                cbf.str(dev.preferred_codec.label());
                if (dev.battery_pct) |bp| {
                    cbf.str(" \xC2\xB7 Battery ");
                    cbf.u32Dec(@min(bp, 100));
                    cbf.str("%");
                }
                txt(c, 82, y +| 44, w -| 360, 22, cbf.slice(), .left, th.muted, row_bg, FONT_SMALL);
                if (w > 280) {
                    const st_lbl = switch (dev.state) {
                        .connected => "CONNECTED",
                        .pairing => "PAIRING...",
                        .paired => "PAIRED",
                        .discovered => "DISCOVERED",
                    };
                    drawPropPill(c, w -| 212, y +| 19, 168, 36, st_lbl, conn, th.fg, row_bg, FONT_META);
                }
            }
        }

        fn drawWaveformSwatchPreview(c: *Os.Canvas, r: canvas4.Rect, pref: device.RefreshPreference, th: Theme) void {
            if (r.w < 16 or r.h < 16) return;
            switch (pref) {
                .quality_gc16 => canvas4.drawGradientBand(c, r, if (th.dark) 244 else 16, if (th.dark) 16 else 244, false),
                .balanced_gc4 => {
                    const tones = if (th.dark) [_]u4{ canvas4.WHITE, canvas4.SILVER, canvas4.DARK_GRAY, canvas4.BLACK } else [_]u4{ canvas4.BLACK, canvas4.SLATE, canvas4.SILVER, canvas4.WHITE };
                    const seg_w: u16 = @max(r.w / 4, 1);
                    for (tones, 0..) |tone, idx| {
                        const sx = r.x +| @as(u16, @intCast(idx)) *| seg_w;
                        c.fillRect(.{ .x = sx, .y = r.y, .w = if (idx == 3) (r.x +| r.w) -| sx else seg_w, .h = r.h }, tone);
                    }
                },
                .fast_du => {
                    c.fillRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }, th.bg);
                    const cw: u16 = @max(r.w / 6, 1);
                    var ci: u16 = 0;
                    while (ci < 6) : (ci += 1) {
                        const sx = r.x +| ci *| cw;
                        const sw = if (ci == 5) (r.x +| r.w) -| sx else cw;
                        if ((ci % 3) == 0) {
                            c.fillRect(.{ .x = sx, .y = r.y, .w = sw, .h = r.h }, th.fg);
                        } else if ((ci % 3) == 1) {
                            canvas4.fillRectDither(c, .{ .x = sx, .y = r.y, .w = sw, .h = r.h }, th.dither_mid);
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
                            c.fillRect(.{ .x = sx, .y = sy, .w = if (cx == 7) (r.x +| r.w) -| sx else cw, .h = if (ry == 2) (r.y +| r.h) -| sy else rh }, if (((cx + ry) & 1) == 0) th.fg else th.bg);
                        }
                    }
                },
            }
            canvas4.strokeRoundedRect(c, r.x, r.y, r.w, r.h, 6, 1, th.border_strong);
        }

        fn drawDisplay(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, th: Theme) void {
            // Dual Frontlight Deck (exact interaction.zig slider hitboxes: y=136 & y=236, x=32..w-32)
            canvas4.drawCardElevated(c, 16, 80, w -| 32, 198, 16, th.surface, th.border, 1);

            const warm = @min(app.display.frontlight_warm_pct, 100);
            var wbf: BufFmt = .{};
            wbf.u32Dec(warm);
            wbf.str("%");
            canvas4.drawIcon(c, .sun, 32, 92, 28, th.fg, th.surface);
            txt(c, 70, 92, w -| 210, 28, "Warm Frontlight", .left, th.fg, th.surface, FONT_TITLE);
            if (w > 180) txt(c, w -| 136, 92, 104, 28, wbf.slice(), .right, th.fg, th.surface, FONT_TITLE);
            canvas4.drawSlider(c, 32, 136, w -| 64, 30, warm, th.fg, th.surface, th.track);

            canvas4.drawRule(c, 32, 178, w -| 64, th.border, false);

            const cool = @min(app.display.frontlight_cool_pct, 100);
            var cbf: BufFmt = .{};
            cbf.u32Dec(cool);
            cbf.str("%");
            canvas4.drawIcon(c, .moon, 32, 192, 28, th.fg, th.surface);
            txt(c, 70, 192, w -| 210, 28, "Cool Frontlight", .left, th.fg, th.surface, FONT_TITLE);
            if (w > 180) txt(c, w -| 136, 192, 104, 28, cbf.slice(), .right, th.fg, th.surface, FONT_TITLE);
            canvas4.drawSlider(c, 32, 236, w -| 64, 30, cool, th.fg, th.surface, th.track);

            // Refresh Waveform cycle row (exact interaction.zig hitbox: x=w-392..w-32, y=292..340)
            canvas4.drawIcon(c, .sliders, 32, 302, 28, th.fg, th.bg);
            txt(c, 70, 292, w -| 480, 48, "Refresh Waveform", .left, th.fg, th.bg, FONT_TITLE);
            if (w > 420) drawPropPill(c, w -| 392, 292, 360, 48, app.display.refresh_pref.label(), true, th.fg, th.bg, FONT_TITLE);

            // Eclipse Dark Mode toggle row (exact interaction.zig hitbox: hitToggle(364), tested (960, 380))
            canvas4.drawIcon(c, .moon, 32, 372, 28, th.fg, th.bg);
            txt(c, 70, 364, w -| 240, 44, "Eclipse Dark Mode", .left, th.fg, th.bg, FONT_TITLE);
            canvas4.drawToggle(c, w -| 136, 364, app.display.dark_mode, th.fg, th.bg);

            // 4 Tactile Bayer-Dithered Waveform Swatch Cards (y=456..676, interactive direct select)
            if (w >= 360) {
                canvas4.drawRule(c, 32, 422, w -| 64, th.border, false);
                txt(c, 32, 430, w -| 64, 20, "WAVEFORM SWATCHES  \xC2\xB7  TAP TO APPLY", .left, th.muted, th.bg, FONT_META);
                const gap: u16 = 16;
                const cw: u16 = (w -| 64 -| gap * 3) / 4;
                for (waveform_prefs, 0..) |pref, idx| {
                    const cx: u16 = 32 +| @as(u16, @intCast(idx)) *| (cw +| gap);
                    const active = (app.display.refresh_pref == pref);
                    const card_bg = if (active) th.surface else th.bg;
                    canvas4.drawCardElevated(c, cx, 456, cw, 220, 14, card_bg, if (active) th.fg else th.border, if (active) 3 else 1);
                    if (active) canvas4.strokeRoundedRect(c, cx +| 1, 457, cw -| 2, 218, 13, 2, th.fg);
                    drawWaveformSwatchPreview(c, .{ .x = cx +| 14, .y = 472, .w = cw -| 28, .h = 84 }, pref, th);
                    txt(c, cx +| 12, 568, cw -| 24, 30, pref.label(), .left, th.fg, card_bg, if (cw >= 200) FONT_TITLE else FONT_META);
                    txt(c, cx +| 12, 602, cw -| 24, 22, pref.subtitle(), .left, th.muted, card_bg, FONT_SMALL);
                    if (active) {
                        drawPropPill(c, cx +| 12, 634, @min(cw -| 24, 108), 28, "ACTIVE", true, th.fg, card_bg, FONT_META);
                        if (cw >= 160) canvas4.drawIcon(c, .check, cx +| cw -| 36, 636, 22, th.fg, card_bg);
                    } else {
                        canvas4.drawRule(c, cx +| 14, 648, cw -| 28, th.border, false);
                    }
                }
            }

            // Panel Specification & Anti-Ghosting Card (y=704..1040)
            if (w > 240) {
                const iw: u16 = w -| 112;
                const hw: u16 = iw / 2;
                canvas4.drawCardElevated(c, 32, 704, w -| 64, 336, 16, th.surface, th.border, 2);
                txt(c, 56, 724, iw, 20, "E-PAPER PANEL SPECIFICATION", .left, th.muted, th.surface, FONT_META);
                txt(c, 56, 748, iw, 32, "ED060KHE \xC2\xB7 Carta 1300 (300 PPI)", .left, th.fg, th.surface, FONT_TITLE);
                canvas4.drawRule(c, 56, 790, iw, th.border, false);

                txt(c, 56, 806, hw, 28, "Panel Geometry", .left, th.muted, th.surface, FONT_BODY);
                txt(c, 56 +| hw, 806, hw, 28, "1072 x 1448 \xC2\xB7 16-Gray", .right, th.fg, th.surface, FONT_BODY);

                var gbf: BufFmt = .{};
                gbf.str("Every ");
                gbf.u32Dec(app.display.gc16_cadence_pages);
                gbf.str(" Pages");
                txt(c, 56, 852, hw, 28, "GC16 Anti-Ghost Cadence", .left, th.muted, th.surface, FONT_BODY);
                txt(c, 56 +| hw, 852, hw, 28, gbf.slice(), .right, th.fg, th.surface, FONT_TITLE);
                const cad_pm: u16 = @intCast((@as(u32, @min(app.display.gc16_cadence_pages, device.DisplaySettings.max_gc16_cadence)) * 1000) / device.DisplaySettings.max_gc16_cadence);
                drawTelemetryBar(c, 56, 890, iw, 16, cad_pm, th, true, null);

                var sbf: BufFmt = .{};
                sbf.u32Dec(app.display.sleep_timeout_s);
                sbf.str(" sec");
                txt(c, 56, 930, hw, 28, "Auto-Sleep Timeout", .left, th.muted, th.surface, FONT_BODY);
                txt(c, 56 +| hw, 930, hw, 28, sbf.slice(), .right, th.fg, th.surface, FONT_TITLE);
                const slp_pm: u16 = @intCast((@as(u32, @min(app.display.sleep_timeout_s, device.DisplaySettings.max_sleep_s)) * 1000) / device.DisplaySettings.max_sleep_s);
                drawTelemetryBar(c, 56, 968, iw, 16, slp_pm, th, false, null);
            }
        }

        fn drawPower(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, th: Theme) void {
            const soc: u8 = @min(app.power.soc_pct, 100);
            const charging = app.power.charge_state.isCharging();

            // Hero 2S Battery Card (y=82..276)
            canvas4.drawCardElevated(c, 24, 82, w -| 48, 194, 16, th.surface, th.border_strong, 2);
            canvas4.drawBatteryIcon(c, 44, 100, 48, soc, charging, th.fg, th.surface);

            var soc_bf: BufFmt = .{};
            soc_bf.u32Dec(soc);
            soc_bf.str("%");
            txt(c, 104, 96, 148, 52, soc_bf.slice(), .left, th.fg, th.surface, FONT_HERO);

            if (w > 540) {
                var mv_bf: BufFmt = .{};
                mv_bf.u32Dec(app.power.pack_mv);
                mv_bf.str(" mV \xC2\xB7 ");
                mv_bf.i32Dec(app.power.current_ma);
                mv_bf.str(" mA");
                txt(c, 256, 108, w -| 520, 34, mv_bf.slice(), .left, th.muted, th.surface, FONT_BODY);
                drawPropPill(c, w -| 256, 104, 212, 38, app.power.charge_state.label(), charging, th.fg, th.surface, FONT_META);
            }

            // Precision SoC Bar with 80% longevity notch
            drawTelemetryBar(c, 44, 164, w -| 88, 28, @as(u16, soc) * 10, th, false, 800);
            if (w > 320) {
                const tick_x: u16 = 45 +| @as(u16, @intCast((@as(u32, w -| 90) * 800) / 1000)) -| 24;
                txt(c, tick_x, 198, 48, 16, "80%", .center, th.muted, th.surface, FONT_SMALL);
            }

            var pd_bf: BufFmt = .{};
            pd_bf.str("USB-C PD: ");
            pd_bf.u32Dec(app.power.pd_voltage.volts());
            pd_bf.str("V / ");
            pd_bf.u32Dec(app.power.pd_watts);
            pd_bf.str("W");
            drawPropPill(c, 44, 222, @min(312, w -| 88), 38, pd_bf.slice(), app.power.pd_watts > 0, th.fg, th.surface, FONT_META);
            if (w > 700) {
                const hv_ready = app.power.pd_watts >= 20 or app.power.desktop_amp_capable;
                drawPropPill(c, w -| 356, 222, 312, 38, if (hv_ready) "HV AMP +/-12V READY" else "HV AMP: NEEDS 20W PD", hv_ready, th.fg, th.surface, FONT_META);
            }

            // 80% Longevity Charge Limit Row (exact interaction.zig hitbox: hitToggle(304), tested (960, 320))
            canvas4.drawCardElevated(c, 24, 292, w -| 48, 68, 14, th.bg, th.border, 1);
            txt(c, 44, 292, w -| 212, 68, "80% Longevity Charge Limit", .left, th.fg, th.bg, FONT_TITLE);
            canvas4.drawToggle(c, w -| 136, 304, app.power.charge_limit_80_pct, th.fg, th.bg);

            // 2S Pack & Safety Telemetry Bars Card (y=384..1016)
            if (w > 240) {
                const iw: u16 = w -| 96;
                const hw: u16 = iw / 2;
                canvas4.drawCardElevated(c, 24, 384, w -| 48, 632, 16, th.surface, th.border, 2);
                txt(c, 48, 406, hw, 22, "2S PACK & SAFETY TELEMETRY", .left, th.muted, th.surface, FONT_META);
                if (w > 540) txt(c, 48 +| hw, 406, hw, 22, "BQ25798 \xC2\xB7 MAX17261 \xC2\xB7 TPS25751S", .right, th.muted, th.surface, FONT_SMALL);
                canvas4.drawRule(c, 48, 438, iw, th.border, false);

                const v_clamped = std.math.clamp(app.power.pack_mv, device.PowerStatus.min_2s_mv, device.PowerStatus.max_2s_mv);
                const v_pm: u16 = @intCast((@as(u32, v_clamped - device.PowerStatus.min_2s_mv) * 1000) / (device.PowerStatus.max_2s_mv - device.PowerStatus.min_2s_mv));
                var vbf: BufFmt = .{};
                vbf.u32Dec(app.power.pack_mv);
                vbf.str(" mV  (6.0-8.4V)");
                txt(c, 48, 456, hw, 28, "Pack Voltage", .left, th.fg, th.surface, FONT_BODY);
                txt(c, 48 +| hw, 456, hw, 28, vbf.slice(), .right, th.fg, th.surface, FONT_TITLE);
                drawTelemetryBar(c, 48, 494, iw, 22, v_pm, th, false, null);

                const health = @min(app.power.health_pct, 100);
                var hbf: BufFmt = .{};
                hbf.u32Dec(health);
                hbf.str("% Nominal");
                txt(c, 48, 544, hw, 28, "Pack Health", .left, th.fg, th.surface, FONT_BODY);
                txt(c, 48 +| hw, 544, hw, 28, hbf.slice(), .right, th.fg, th.surface, FONT_TITLE);
                drawTelemetryBar(c, 48, 582, iw, 22, @as(u16, health) * 10, th, true, null);

                var dbf: BufFmt = .{};
                dbf.u32Dec(app.power.cell_delta_mv);
                dbf.str(" mV  (");
                dbf.str(if (app.power.cell_delta_mv <= 30) "Balanced)" else "Check)");
                txt(c, 48, 632, hw, 28, "Cell Balance Delta", .left, th.fg, th.surface, FONT_BODY);
                txt(c, 48 +| hw, 632, hw, 28, dbf.slice(), .right, th.fg, th.surface, FONT_TITLE);
                drawTelemetryBar(c, 48, 670, iw, 22, @min(app.power.cell_delta_mv *| 10, 1000), th, true, 300);

                canvas4.drawRule(c, 48, 724, iw, th.border, false);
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
                txt(c, 48, 744, hw, 22, "CHARGE CYCLES", .left, th.muted, th.surface, FONT_META);
                txt(c, 48, 772, hw, 34, cy_bf.slice(), .left, th.fg, th.surface, FONT_TITLE);
                txt(c, 48 +| hw, 744, hw, 22, "ESTIMATED RUNTIME", .right, th.muted, th.surface, FONT_META);
                txt(c, 48 +| hw, 772, hw, 34, rt_bf.slice(), .right, th.fg, th.surface, FONT_TITLE);

                // Desktop HV Amp Power Budget Arc Strip (y=838..984)
                canvas4.drawCardElevated(c, 48, 838, iw, 146, 14, th.bg, th.border, 1);
                const pd_pm: u16 = @intCast((@as(u32, @min(app.power.pd_watts, 45)) * 1000) / 45);
                canvas4.drawArcGauge(c, 114, 914, 42, 8, -135, 270, pd_pm, th.fg, th.track, th.bg);
                var wbf: BufFmt = .{};
                wbf.u32Dec(app.power.pd_watts);
                wbf.str("W");
                txt(c, 76, 896, 76, 36, wbf.slice(), .center, th.fg, th.bg, FONT_META);

                const amp_ready = app.power.pd_watts >= 20 or app.power.desktop_amp_capable;
                txt(c, 180, 860, w -| 256, 32, "Desktop HV Amp (+/-12V Rail)", .left, th.fg, th.bg, FONT_TITLE);
                txt(c, 180, 898, w -| 256, 28, if (amp_ready) "USB-C PD Ready (>= 20W Negotiated)" else "Portable Mode (Needs USB-C PD >= 20W)", .left, th.muted, th.bg, FONT_BODY);
                txt(c, 180, 936, w -| 256, 22, "Rev 1.1 J201 Pack Current Cap: 3.0 A Continuous", .left, th.muted, th.bg, FONT_SMALL);
            }
        }

        fn drawStorage(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, th: Theme) void {
            const sd_total = app.storage.sd_total_mib;
            const sd_used = @min(app.storage.sdUsedMib(), sd_total);
            const sd_pct: u16 = if (sd_total > 0) @intCast((@as(u64, sd_used) * 1000) / sd_total) else 0;

            canvas4.drawCardElevated(c, 24, 84, w -| 48, 286, 16, th.surface, th.border, 2);
            canvas4.drawIcon(c, .storage, 44, 102, 32, th.fg, th.surface);
            txt(c, 88, 100, w -| 320, 36, if (app.storage.sd_mounted) "microSD Storage" else "microSD Ejected", .left, th.fg, th.surface, FONT_TITLE);
            if (w > 340) drawPropPill(c, w -| 200, 102, 152, 32, if (app.storage.sd_mounted) "MOUNTED" else "EJECTED", app.storage.sd_mounted, th.fg, th.surface, FONT_META);

            const bw: u16 = w -| 88;
            if (bw > 24) {
                canvas4.fillRoundedRect(c, 44, 158, bw, 34, 10, th.track);
                if (sd_total > 0) {
                    const iw: u64 = bw -| 2;
                    const segs = [_]struct { mib: u64, dg: ?u8 }{
                        .{ .mib = app.storage.sd_books_mib, .dg = null },
                        .{ .mib = app.storage.sd_audio_mib, .dg = th.dither_strong },
                        .{ .mib = app.storage.sd_photos_mib, .dg = th.dither_mid },
                        .{ .mib = @as(u64, app.storage.sd_apps_mib) + app.storage.sd_other_mib, .dg = th.dither_soft },
                    };
                    var cur_x: u16 = 45;
                    var rem: u64 = iw;
                    for (segs) |sg| {
                        const sw: u16 = @intCast(@min((sg.mib * iw) / sd_total, rem));
                        if (sw > 0) {
                            if (sg.dg) |dg| {
                                canvas4.fillRectDither(c, .{ .x = cur_x, .y = 159, .w = sw, .h = 32 }, dg);
                            } else {
                                c.fillRect(.{ .x = cur_x, .y = 159, .w = sw, .h = 32 }, th.fg);
                            }
                            cur_x = cur_x +| sw;
                            rem -= sw;
                        }
                    }
                }
                canvas4.strokeRoundedRect(c, 44, 158, bw, 34, 10, 1, th.border_strong);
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
            txt(c, 44, 204, bw, 28, sdbf.slice(), .left, th.fg, th.surface, FONT_BODY);

            if (w >= 480) {
                const items = [_]struct { lbl: []const u8, mib: u32, dg: ?u8 }{
                    .{ .lbl = "BOOKS", .mib = app.storage.sd_books_mib, .dg = null },
                    .{ .lbl = "AUDIO", .mib = app.storage.sd_audio_mib, .dg = th.dither_strong },
                    .{ .lbl = "PHOTOS", .mib = app.storage.sd_photos_mib, .dg = th.dither_mid },
                    .{ .lbl = "OTHER", .mib = app.storage.sd_apps_mib +| app.storage.sd_other_mib, .dg = th.dither_soft },
                };
                const cw: u16 = bw / 4;
                for (items, 0..) |item, idx| {
                    const lx: u16 = 44 +| @as(u16, @intCast(idx)) *| cw;
                    if (item.dg) |dg| canvas4.fillRectDither(c, .{ .x = lx, .y = 258, .w = 18, .h = 18 }, dg) else c.fillRect(.{ .x = lx, .y = 258, .w = 18, .h = 18 }, th.fg);
                    canvas4.strokeRoundedRect(c, lx, 258, 18, 18, 3, 1, th.border_strong);
                    txt(c, lx +| 26, 256, cw -| 34, 22, item.lbl, .left, th.muted, th.surface, FONT_META);
                    var mbf: BufFmt = .{};
                    mbf.u32Dec(item.mib);
                    mbf.str(" MiB");
                    txt(c, lx, 290, cw -| 12, 28, mbf.slice(), .left, th.fg, th.surface, FONT_BODY);
                }
            }

            const nor_total = app.storage.nor_total_mib;
            const nor_used = @min(app.storage.nor_used_mib, nor_total);
            const nor_pct: u16 = if (nor_total > 0) @intCast((@as(u64, nor_used) * 1000) / nor_total) else 0;
            canvas4.drawCardElevated(c, 24, 394, w -| 48, 172, 16, th.surface, th.border, 2);
            txt(c, 44, 414, w -| 240, 34, "Octal NOR Flash (64 MiB)", .left, th.fg, th.surface, FONT_TITLE);
            var nbf: BufFmt = .{};
            nbf.u32Dec(nor_used);
            nbf.str(" / ");
            nbf.u32Dec(nor_total);
            nbf.str(" MiB");
            if (w > 340) txt(c, w -| 228, 414, 184, 34, nbf.slice(), .right, th.muted, th.surface, FONT_BODY);
            drawTelemetryBar(c, 44, 466, bw, 26, nor_pct, th, false, null);
            var fbf: BufFmt = .{};
            fbf.u32Dec(app.storage.norFreeMib());
            fbf.str(" MiB Available for Firmware & Assets");
            txt(c, 44, 510, bw, 26, fbf.slice(), .left, th.muted, th.surface, FONT_SMALL);
        }

        fn drawThermal(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, th: Theme) void {
            canvas4.drawCardElevated(c, 24, 84, w -| 48, 92, 16, th.surface, th.border_strong, 2);
            canvas4.drawIcon(c, .thermal, 44, 108, 40, th.fg, th.surface);
            txt(c, 96, 98, w -| 320, 22, "THERMAL TIER", .left, th.muted, th.surface, FONT_META);
            txt(c, 96, 124, w -| 320, 36, app.thermal.tier.label(), .left, th.fg, th.surface, FONT_TITLE);
            if (w > 420) {
                var pk: [16]u8 = undefined;
                txt(c, w -| 244, 104, 200, 52, device.ThermalTelemetry.formatTempC(app.thermal.peakTempDc(), &pk), .right, th.fg, th.surface, FONT_HERO);
            }

            const temps = [_]struct { lbl: []const u8, sub: []const u8, dc: i16 }{
                .{ .lbl = "Board TMP1075", .sub = "Mainboard Logic Zone", .dc = app.thermal.board_temp_dc },
                .{ .lbl = "Headphone Amp", .sub = "Discrete +/-12V Stage", .dc = app.thermal.amp_temp_dc },
                .{ .lbl = "EPD HV PMIC", .sub = "TPS651851 Panel Rail", .dc = app.thermal.epd_pmic_temp_dc },
                .{ .lbl = "2S Pack NTC", .sub = "Battery Pack Thermistor", .dc = app.thermal.battery_temp_dc },
            };
            for (temps, 0..) |row, idx| {
                const y: u16 = @intCast(200 + idx * 124);
                canvas4.drawCardElevated(c, 24, y, w -| 48, 108, 14, th.bg, th.border, 1);
                txt(c, 44, y +| 14, w -| 260, 30, row.lbl, .left, th.fg, th.bg, FONT_TITLE);
                txt(c, 44, y +| 44, w -| 260, 20, row.sub, .left, th.muted, th.bg, FONT_SMALL);
                var tbuf: [16]u8 = undefined;
                if (w > 260) txt(c, w -| 220, y +| 16, 176, 36, device.ThermalTelemetry.formatTempC(row.dc, &tbuf), .right, th.fg, th.bg, FONT_TITLE);
                const clamped_dc: i32 = std.math.clamp(@as(i32, row.dc), 0, 800);
                const pm: u16 = @intCast((@as(u32, @intCast(clamped_dc)) * 1000) / 800);
                drawTelemetryBar(c, 44, y +| 74, w -| 88, 18, pm, th, true, 750);
            }
        }

        fn drawOta(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, th: Theme) void {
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
            canvas4.drawCardElevated(c, 24, 84, w -| 48, 120, 16, th.surface, th.border, 2);
            canvas4.drawIcon(c, .ota, 44, 100, 32, th.fg, th.surface);
            txt(c, 88, 98, w -| 132, 36, lbl, .left, th.fg, th.surface, FONT_TITLE);
            drawTelemetryBar(c, 44, 152, w -| 88, 24, @as(u16, @min(app.ota.download_pct, 100)) * 10, th, true, null);

            // Exact interaction.zig OTA action hitbox: x=32..352, y=224..292
            const btn_lbl = switch (app.ota.state) {
                .update_available => "DOWNLOAD & APPLY",
                .ready_to_reboot => "REBOOT & SWAP",
                else => "CHECK / APPLY",
            };
            drawPropPill(c, 32, 224, @min(320, w -| 64), 68, btn_lbl, true, th.fg, th.bg, FONT_TITLE);

            if (w > 240) {
                const iw: u16 = w -| 96;
                canvas4.drawCardElevated(c, 24, 320, w -| 48, 212, 16, th.bg, th.border, 1);
                txt(c, 48, 340, iw, 22, "DUAL-BANK OTA SAFETY", .left, th.muted, th.bg, FONT_META);
                canvas4.drawRule(c, 48, 370, iw, th.border, false);
                txt(c, 48, 388, iw, 30, if (app.about.active_slot == .bank_a) "Active Slot: Bank A (MRAM_APP_A)" else "Active Slot: Bank B (MRAM_APP_B)", .left, th.fg, th.bg, FONT_BODY);
                txt(c, 48, 430, iw, 30, "Cryptographic Verification: Ed25519 Signed Manifest", .left, th.muted, th.bg, FONT_BODY);
                txt(c, 48, 472, iw, 30, if (app.power.allowsOtaUpdate()) "Battery Guard: OK (>= 20% or USB-C Charging)" else "Battery Guard: Blocked (Charge >= 20% to Update)", .left, th.fg, th.bg, FONT_BODY);
            }
        }

        fn drawAbout(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, th: Theme) void {
            canvas4.drawCardElevated(c, 24, 84, w -| 48, 152, 16, th.surface, th.border_strong, 2);
            canvas4.drawIcon(c, .info, 44, 108, 36, th.fg, th.surface);
            txt(c, 94, 104, w -| 280, 38, app.about.board_name, .left, th.fg, th.surface, FONT_TITLE);
            var sbf: BufFmt = .{};
            sbf.str("SDRAM ");
            sbf.u32Dec(app.about.sdram_mib);
            sbf.str(" MiB \xC2\xB7 Octal NOR ");
            sbf.u32Dec(app.about.nor_mib);
            sbf.str(" MiB");
            txt(c, 94, 148, w -| 140, 28, sbf.slice(), .left, th.muted, th.surface, FONT_BODY);
            if (w > 400) drawPropPill(c, w -| 184, 104, 136, 36, if (app.about.active_slot == .bank_a) "BANK A" else "BANK B", true, th.fg, th.surface, FONT_META);

            if (w > 240) {
                const iw: u16 = w -| 96;
                const hw: u16 = iw / 2;
                canvas4.drawCardElevated(c, 24, 260, w -| 48, 296, 16, th.bg, th.border, 1);
                txt(c, 48, 280, iw, 22, "SUBSYSTEM FIRMWARE VERSIONS", .left, th.muted, th.bg, FONT_META);
                const rows = [_]struct { lbl: []const u8, ver: []const u8 }{
                    .{ .lbl = "Main OS Firmware", .ver = app.about.firmware_ver },
                    .{ .lbl = "ESP32-C6 Wi-Fi Link", .ver = app.about.c6_fw_ver },
                    .{ .lbl = "FSC-BT1058 Bluetooth", .ver = app.about.bt_fw_ver },
                    .{ .lbl = "XMOS XU316 USB Audio", .ver = app.about.xu316_fw_ver },
                };
                for (rows, 0..) |row, idx| {
                    const ry: u16 = @intCast(316 + idx * 58);
                    canvas4.drawRule(c, 48, ry, iw, th.border, false);
                    txt(c, 48, ry +| 14, hw, 32, row.lbl, .left, th.fg, th.bg, FONT_BODY);
                    txt(c, 48 +| hw, ry +| 14, hw, 32, row.ver, .right, th.fg, th.bg, FONT_TITLE);
                }
            }
        }

        fn drawFactoryReset(app: *const settings_app.SettingsApp, c: *Os.Canvas, w: u16, h: u16, th: Theme) void {
            txt(c, 32, 88, w -| 64, 32, "Erase user settings, Wi-Fi credentials, and pairing keys", .left, th.muted, th.bg, FONT_BODY);

            // Exact interaction.zig toggle hitbox: hitToggle(140)
            canvas4.drawCardElevated(c, 24, 130, w -| 48, 66, 14, th.surface, th.border, 1);
            txt(c, 44, 130, w -| 212, 66, "Keep microSD Media", .left, th.fg, th.surface, FONT_TITLE);
            canvas4.drawToggle(c, w -| 136, 140, app.reset.keep_sd_media, th.fg, th.surface);

            if (app.reset.stage == .warning_prompt or app.reset.stage == .final_confirmation) {
                const mw: u16 = @min(660, w -| 80);
                const mh: u16 = 232;
                const mx: u16 = (w -| mw) / 2;
                const my: u16 = (h -| mh) / 2;
                canvas4.drawCardElevated(c, mx, my, mw, mh, 18, th.surface, th.fg, 3);
                canvas4.strokeRoundedRect(c, mx, my, mw, mh, 18, 3, th.fg);
                canvas4.drawIcon(c, .reset, mx +| (mw / 2) -| 18, my +| 26, 36, th.fg, th.surface);
                const prompt = if (app.reset.stage == .warning_prompt) "PROCEED TO FACTORY RESET?" else "FINAL CONFIRM: ERASE NOW?";
                txt(c, mx +| 24, my +| 84, mw -| 48, 44, prompt, .center, th.fg, th.surface, FONT_TITLE);
                const sub = if (app.reset.keep_sd_media) "microSD books and audio will be preserved" else "All internal settings and SD media will be wiped";
                txt(c, mx +| 24, my +| 144, mw -| 48, 34, sub, .center, th.muted, th.surface, FONT_BODY);
            }
        }
    };
}

test "settings renderer draws distinct framebuffers across sections and light/dark inversion" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = canvas4.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(canvas4);

    var s = settings_app.SettingsApp.init();
    _ = R.draw(&s, &canvas);
    const crc_root_light = canvas.crc32();

    s.handleAction(.display_toggle_dark_mode);
    _ = R.draw(&s, &canvas);
    const crc_root_dark = canvas.crc32();
    s.handleAction(.display_toggle_dark_mode);

    s.handleAction(.{ .open_section = .display });
    _ = R.draw(&s, &canvas);
    const crc_display_gc16 = canvas.crc32();
    s.handleAction(.{ .display_set_refresh = .ultra_a2 });
    _ = R.draw(&s, &canvas);
    const crc_display_a2 = canvas.crc32();

    s.handleAction(.{ .open_section = .wifi });
    s.handleAction(.wifi_toggle);
    try s.wifi.addScanResult("StudioNet", -54, 6, .wpa3, true);
    _ = R.draw(&s, &canvas);
    const crc_wifi = canvas.crc32();

    s.handleAction(.{ .open_section = .power });
    _ = R.draw(&s, &canvas);
    const crc_power = canvas.crc32();

    s.handleAction(.{ .open_section = .factory_reset });
    s.handleAction(.factory_reset_begin);
    _ = R.draw(&s, &canvas);
    const crc_reset = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_root_light != crc_root_dark);
    try std.testing.expect(crc_display_gc16 != crc_display_a2);
    try std.testing.expect(crc_root_light != crc_wifi);
    try std.testing.expect(crc_wifi != crc_power);
    try std.testing.expect(crc_power != crc_reset);
}

test "settings renderer survives narrow canvases and clamped extreme storage/slider values" {
    const R = Renderer(canvas4);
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
        const buf_len = (@as(usize, d.w) * d.h + 1) / 2;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var canvas = canvas4.Canvas{ .w = d.w, .h = d.h, .pixels = buf };
        for (sections) |sec| {
            s.section = sec;
            _ = R.draw(&s, &canvas);
        }
        s.storage.sd_total_mib = 0;
        s.storage.nor_total_mib = 0;
        s.section = .storage;
        _ = R.draw(&s, &canvas);
        try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    }
}
