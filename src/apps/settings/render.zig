//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 16-gray E-Paper renderer for the first-party Settings app.
//! Renders a clean sectioned monochrome root menu with icons, live current
//! values, and chevrons, plus detail panels for Wi-Fi, Bluetooth, Display,
//! 2S Power, Storage, Thermal, OTA, About, and Factory Reset.

const std = @import("std");
const canvas4 = @import("canvas4");
const settings_app = @import("app.zig");
const device = @import("device.zig");

const menu_sections = [_]settings_app.Section{
    .wifi,
    .bluetooth,
    .display,
    .power,
    .storage,
    .thermal,
    .ota,
    .about,
    .factory_reset,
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
            const dark = app.display.dark_mode;
            const bg: u4 = if (dark) canvas4.BLACK else canvas4.WHITE;
            const fg: u4 = if (dark) canvas4.WHITE else canvas4.BLACK;
            const muted: u4 = if (dark) canvas4.SILVER else canvas4.SLATE;
            const surface: u4 = if (dark) canvas4.INK_SOFT else canvas4.PAPER_WARM;
            const border: u4 = if (dark) canvas4.MID_GRAY else canvas4.SILVER;

            canvas.clear(bg);
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 68 }, surface);
            canvas4.drawRule(canvas, 0, 68, w, fg, false);
            if (app.section != .root_menu) {
                // Exact interaction.zig header back pill: x=16..152, y=12..56
                canvas4.drawPill(canvas, 16, 12, 136, 44, "< BACK", false, fg, bg, 2);
                canvas4.drawTextBold(canvas, 174, 24, app.section.title(), fg, 2);
            } else {
                canvas4.drawTextBold(canvas, 28, 24, app.section.title(), fg, 2);
                if (w > 260) {
                    canvas4.drawPill(canvas, w - 180, 14, 152, 40, if (dark) "DARK MODE" else "E-PAPER", false, fg, bg, 1);
                }
            }

            switch (app.section) {
                .root_menu => drawRootMenu(app, canvas, w, fg, bg, muted, surface, border),
                .wifi => drawWifi(app, canvas, w, fg, bg, muted, surface, border),
                .bluetooth => drawBluetooth(app, canvas, w, fg, bg, muted, surface, border),
                .display => drawDisplay(app, canvas, w, fg, bg, muted, surface, border),
                .power => drawPower(app, canvas, w, fg, bg, muted, surface, border),
                .storage => drawStorage(app, canvas, w, fg, bg, surface),
                .thermal => drawThermal(app, canvas, w, fg, muted, surface, border),
                .ota => drawOta(app, canvas, w, fg, bg, surface),
                .about => drawAbout(app, canvas, w, fg, muted, surface, border),
                .factory_reset => drawFactoryReset(app, canvas, w, h, fg, bg, surface),
            }

            return .{ .section = app.section, .dark_mode = dark };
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

        fn sectionValue(app: *const settings_app.SettingsApp, sec: settings_app.Section, buf: []u8) []const u8 {
            return switch (sec) {
                .wifi => if (app.wifi.enabled) "On" else "Off",
                .bluetooth => if (app.bt.enabled) "On" else "Off",
                .display => std.fmt.bufPrint(buf, "{s}  {s}", .{
                    app.display.refresh_pref.label(),
                    if (app.display.dark_mode) "Dark" else "Light",
                }) catch "",
                .power => std.fmt.bufPrint(buf, "{d}%  {d}V PD", .{
                    app.power.soc_pct,
                    app.power.pd_voltage.volts(),
                }) catch "",
                .storage => if (app.storage.sd_mounted) "SD Mounted" else "SD Ejected",
                .thermal => app.thermal.tier.label(),
                .ota => if (app.ota.state == .up_to_date) "Up to date" else "Check",
                .about => app.about.firmware_ver,
                .factory_reset => "Reset",
                .root_menu => "",
            };
        }

        fn drawRootMenu(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4, muted: u4, surface: u4, border: u4) void {
            for (menu_sections, 0..) |sec, i| {
                // Exact interaction.zig row layout: y = 84 + i * 96, height = 84
                const y: u16 = @intCast(84 + i * 96);
                const sel = (i == app.menu_index);
                const row_bg = if (sel) surface else bg;
                canvas4.drawCard(canvas, 24, y, w -| 48, 82, 14, row_bg, if (sel) fg else border, if (sel) 2 else 1, false);
                canvas4.drawIcon(canvas, sectionIcon(sec), 42, y +| 23, 36, fg, row_bg);
                canvas4.drawTextBold(canvas, 96, y +| 30, sec.title(), fg, 2);

                var vbuf: [48]u8 = undefined;
                const val = sectionValue(app, sec, &vbuf);
                if (w > 440 and val.len > 0) {
                    const vw = canvas4.textWidth(val, 2);
                    const vx: u16 = (w -| 84) -| @min(vw, 320);
                    canvas4.drawTextFit(canvas, vx, y +| 30, 320, val, muted, 2, false);
                }
                if (w > 88) {
                    canvas4.drawChevron(canvas, w -| 62, y +| 32, 16, .right, muted);
                }
            }
        }

        fn drawWifi(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4, muted: u4, surface: u4, border: u4) void {
            canvas4.drawCard(canvas, 24, 84, w -| 48, 68, 14, surface, border, 1, false);
            canvas4.drawTextBold(canvas, 44, 108, "Wi-Fi Radio (ESP32-C6)", fg, 2);
            canvas4.drawToggle(canvas, w -| 136, 94, app.wifi.enabled, fg, bg);

            canvas4.drawText(canvas, 32, 174, @tagName(app.wifi.state), muted, 2);
            canvas4.drawRule(canvas, 24, 218, w -| 48, border, false);

            var i: usize = 0;
            while (i < app.wifi.ap_count) : (i += 1) {
                const y: u16 = @intCast(248 + i * 80);
                const ap = &app.wifi.aps[i];
                const sel = (i == app.wifi.selected_index);
                canvas4.drawCard(canvas, 24, y, w -| 48, 68, 12, if (sel) surface else bg, if (sel) fg else border, if (sel) 2 else 1, false);
                canvas4.drawIcon(canvas, .wifi, 42, y +| 18, 30, fg, if (sel) surface else bg);
                canvas4.drawTextBold(canvas, 84, y +| 24, ap.ssid(), fg, 2);
                if (w > 260) {
                    canvas4.drawPill(canvas, w - 200, y +| 18, 152, 32, ap.security.label(), false, fg, bg, 1);
                }
            }
        }

        fn drawBluetooth(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4, muted: u4, surface: u4, border: u4) void {
            canvas4.drawCard(canvas, 24, 84, w -| 48, 68, 14, surface, border, 1, false);
            canvas4.drawTextBold(canvas, 44, 108, "Bluetooth Audio (LDAC / aptX)", fg, 2);
            canvas4.drawToggle(canvas, w -| 136, 94, app.bt.enabled, fg, bg);

            var i: usize = 0;
            while (i < app.bt.device_count) : (i += 1) {
                const y: u16 = @intCast(184 + i * 84);
                const dev = &app.bt.devices[i];
                canvas4.drawCard(canvas, 24, y, w -| 48, 72, 12, if ((dev.state == .connected)) surface else bg, if ((dev.state == .connected)) fg else border, if ((dev.state == .connected)) 2 else 1, false);
                canvas4.drawTextBold(canvas, 44, y +| 14, dev.name(), fg, 2);
                canvas4.drawText(canvas, 44, y +| 44, dev.preferred_codec.label(), muted, 2);
                if ((dev.state == .connected) and w > 240) {
                    canvas4.drawPill(canvas, w - 216, y +| 18, 168, 36, "CONNECTED", true, fg, bg, 1);
                }
            }
        }

        fn drawDisplay(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4, muted: u4, surface: u4, border: u4) void {
            // Warm & Cool Frontlight Sliders (exact interaction.zig hitboxes: y=136 & y=236)
            var wbuf: [16]u8 = undefined;
            const wpct = std.fmt.bufPrint(&wbuf, "{d}%", .{app.display.frontlight_warm_pct}) catch "";
            canvas4.drawIcon(canvas, .warmth, 32, 92, 28, fg, bg);
            canvas4.drawTextBold(canvas, 70, 96, "Warm Frontlight", fg, 2);
            if (w > 140) canvas4.drawTextBold(canvas, w - 112, 96, wpct, fg, 2);
            canvas4.drawSlider(canvas, 32, 136, w -| 64, 30, app.display.frontlight_warm_pct, fg, bg, surface);

            var cbuf: [16]u8 = undefined;
            const cpct = std.fmt.bufPrint(&cbuf, "{d}%", .{app.display.frontlight_cool_pct}) catch "";
            canvas4.drawIcon(canvas, .cool, 32, 192, 28, fg, bg);
            canvas4.drawTextBold(canvas, 70, 196, "Cool Frontlight", fg, 2);
            if (w > 140) canvas4.drawTextBold(canvas, w - 112, 196, cpct, fg, 2);
            canvas4.drawSlider(canvas, 32, 236, w -| 64, 30, app.display.frontlight_cool_pct, fg, bg, surface);

            // Refresh Waveform pill (exact interaction.zig hitbox: y=292..340)
            canvas4.drawTextBold(canvas, 32, 306, "Refresh Waveform", fg, 2);
            if (w > 420) {
                const px: u16 = w - 392;
                canvas4.drawPill(canvas, px, 292, 360, 48, app.display.refresh_pref.label(), true, fg, bg, 2);
            }

            // Eclipse Dark Mode toggle (exact interaction.zig hitbox: y=364..408)
            canvas4.drawTextBold(canvas, 32, 376, "Eclipse Dark Mode", fg, 2);
            canvas4.drawToggle(canvas, w -| 136, 364, app.display.dark_mode, fg, bg);

            // Panel telemetry card
            if (w > 120) {
                canvas4.drawCard(canvas, 32, 448, w -| 64, 176, 16, surface, border, 2, false);
                canvas4.drawTextBold(canvas, 56, 468, "E-PAPER PANEL SPECIFICATION", fg, 2);
                canvas4.drawRule(canvas, 56, 498, w -| 112, border, false);
                canvas4.drawText(canvas, 56, 514, "ED060KHE 1072x1448  (300 PPI, 16-Gray)", fg, 2);
                var gbuf: [48]u8 = undefined;
                const gstr = std.fmt.bufPrint(&gbuf, "GC16 Anti-Ghost Cadence: Every {d} Pages", .{app.display.gc16_cadence_pages}) catch "";
                canvas4.drawText(canvas, 56, 550, gstr, muted, 2);
                var sbuf: [48]u8 = undefined;
                const sstr = std.fmt.bufPrint(&sbuf, "Auto-Sleep Timeout: {d} sec", .{app.display.sleep_timeout_s}) catch "";
                canvas4.drawText(canvas, 56, 584, sstr, muted, 2);
            }
        }

        fn drawPower(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4, muted: u4, surface: u4, border: u4) void {
            var pbuf: [48]u8 = undefined;
            const summary = std.fmt.bufPrint(&pbuf, "2S Battery  {d}%  ({d} mV)", .{
                app.power.soc_pct,
                app.power.pack_mv,
            }) catch "";
            canvas4.drawIcon(canvas, .battery, 32, 92, 32, fg, bg);
            canvas4.drawTextBold(canvas, 76, 98, summary, fg, 2);
            canvas4.drawProgressBar(canvas, 32, 144, w -| 64, 24, @as(u16, app.power.soc_pct) * 10, fg, surface, fg, false);

            var pdbuf: [48]u8 = undefined;
            const pd_str = std.fmt.bufPrint(&pdbuf, "USB-C PD: {d}V / {d}W", .{
                app.power.pd_voltage.volts(),
                app.power.pd_watts,
            }) catch "";
            canvas4.drawPill(canvas, 32, 192, 260, 40, app.power.charge_state.label(), false, fg, bg, 2);
            if (w > 600) {
                canvas4.drawPill(canvas, 312, 192, 320, 40, pd_str, true, fg, bg, 2);
            }

            canvas4.drawTextBold(canvas, 32, 316, "80% Longevity Charge Limit", fg, 2);
            canvas4.drawToggle(canvas, w -| 136, 304, app.power.charge_limit_80_pct, fg, bg);

            if (w > 120) {
                canvas4.drawCard(canvas, 32, 384, w -| 64, 212, 16, surface, border, 2, false);
                canvas4.drawTextBold(canvas, 56, 404, "2S PACK & SAFETY TELEMETRY", fg, 2);
                canvas4.drawRule(canvas, 56, 434, w -| 112, border, false);
                var t1: [64]u8 = undefined;
                const l1 = std.fmt.bufPrint(&t1, "Cell Delta: {d} mV   Pack Health: {d}%", .{
                    app.power.cell_delta_mv,
                    app.power.health_pct,
                }) catch "";
                canvas4.drawText(canvas, 56, 452, l1, fg, 2);
                var t2: [64]u8 = undefined;
                const l2 = std.fmt.bufPrint(&t2, "Charge Cycles: {d}   Est. Runtime: {d} min", .{
                    app.power.cycle_count,
                    app.power.time_to_empty_min,
                }) catch "";
                canvas4.drawText(canvas, 56, 492, l2, muted, 2);
                const amp_msg = if (app.power.pd_watts >= 20 or app.power.desktop_amp_capable)
                    "Desktop HV Amp (+/-12V): USB-C PD Ready"
                else
                    "Desktop HV Amp (+/-12V): Needs PD >= 20W";
                canvas4.drawTextBold(canvas, 56, 536, amp_msg, fg, 2);
            }
        }

        fn drawStorage(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4, surface: u4) void {
            _ = bg;
            const sd_used = @min(app.storage.sdUsedMib(), app.storage.sd_total_mib);
            const sd_pct: u16 = if (app.storage.sd_total_mib > 0)
                @intCast((@as(u64, sd_used) * 1000) / app.storage.sd_total_mib)
            else
                0;
            canvas4.drawTextBold(canvas, 32, 96, if (app.storage.sd_mounted) "microSD Mounted" else "microSD Ejected", fg, 2);
            canvas4.drawProgressBar(canvas, 32, 140, w -| 64, 24, sd_pct, fg, surface, fg, false);

            const nor_used = @min(app.storage.nor_used_mib, app.storage.nor_total_mib);
            const nor_pct: u16 = if (app.storage.nor_total_mib > 0)
                @intCast((@as(u64, nor_used) * 1000) / app.storage.nor_total_mib)
            else
                0;
            canvas4.drawTextBold(canvas, 32, 212, "Octal NOR (64 MiB)", fg, 2);
            canvas4.drawProgressBar(canvas, 32, 256, w -| 64, 24, nor_pct, fg, surface, fg, false);
        }

        fn drawThermal(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, muted: u4, surface: u4, border: u4) void {
            canvas4.drawCard(canvas, 32, 92, w -| 64, 68, 14, surface, fg, 2, false);
            canvas4.drawTextBold(canvas, 52, 116, app.thermal.tier.label(), fg, 2);

            const temps = [_]struct { lbl: []const u8, dc: i16 }{
                .{ .lbl = "Board TMP1075", .dc = app.thermal.board_temp_dc },
                .{ .lbl = "Headphone Amp", .dc = app.thermal.amp_temp_dc },
                .{ .lbl = "EPD HV PMIC", .dc = app.thermal.epd_pmic_temp_dc },
                .{ .lbl = "2S Pack NTC", .dc = app.thermal.battery_temp_dc },
            };
            for (temps, 0..) |row, idx| {
                const y: u16 = @intCast(192 + idx * 68);
                var tbuf: [16]u8 = undefined;
                canvas4.drawText(canvas, 36, y, row.lbl, muted, 2);
                canvas4.drawTextBold(canvas, w -| 200, y, device.ThermalTelemetry.formatTempC(row.dc, &tbuf), fg, 2);
                canvas4.drawRule(canvas, 32, y +| 40, w -| 64, border, false);
            }
        }

        fn drawOta(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, bg: u4, surface: u4) void {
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
            canvas4.drawTextBold(canvas, 32, 100, lbl, fg, 2);
            canvas4.drawProgressBar(canvas, 32, 152, w -| 64, 24, @as(u16, app.ota.download_pct) * 10, fg, surface, fg, false);
            canvas4.drawPill(canvas, 32, 224, 320, 68, "CHECK / APPLY", true, fg, bg, 2);
        }

        fn drawAbout(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, fg: u4, muted: u4, surface: u4, border: u4) void {
            canvas4.drawCard(canvas, 32, 92, w -| 64, 224, 16, surface, border, 2, false);
            canvas4.drawTextBold(canvas, 56, 114, app.about.board_name, fg, 2);
            canvas4.drawText(canvas, 56, 154, app.about.firmware_ver, fg, 2);
            canvas4.drawRule(canvas, 56, 190, w -| 112, border, false);
            canvas4.drawText(canvas, 56, 208, app.about.c6_fw_ver, muted, 2);
            canvas4.drawText(canvas, 56, 240, app.about.bt_fw_ver, muted, 2);
            canvas4.drawText(canvas, 56, 272, app.about.xu316_fw_ver, muted, 2);
        }

        fn drawFactoryReset(app: *const settings_app.SettingsApp, canvas: *Os.Canvas, w: u16, h: u16, fg: u4, bg: u4, surface: u4) void {
            canvas4.drawText(canvas, 32, 96, "Erase user settings and pairing keys", fg, 2);
            canvas4.drawTextBold(canvas, 32, 152, "Keep microSD Media", fg, 2);
            canvas4.drawToggle(canvas, w -| 136, 140, app.reset.keep_sd_media, fg, bg);

            if (app.reset.stage == .warning_prompt or app.reset.stage == .final_confirmation) {
                const mw: u16 = @min(660, w -| 80);
                const mh: u16 = 220;
                const mx: u16 = (w -| mw) / 2;
                const my: u16 = (h -| mh) / 2;
                canvas4.drawCard(canvas, mx, my, mw, mh, 18, surface, fg, 4, true);
                const prompt = if (app.reset.stage == .warning_prompt)
                    "PROCEED TO FACTORY RESET?"
                else
                    "FINAL CONFIRM: ERASE NOW?";
                canvas4.drawTextCentered(canvas, .{ .x = mx +| 24, .y = my +| 50, .w = mw -| 48, .h = 48 }, prompt, fg, 2, true);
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
