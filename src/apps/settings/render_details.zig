//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Detail section renderers (Storage, Thermal, OTA, About, Factory Reset) for
//! the System Settings app using `ui_gfx.RenderCtx` and `layout.Layout`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_app = @import("app.zig");
const device = @import("device.zig");
const system = @import("system.zig");
const layout = @import("layout.zig");
const interaction = @import("interaction.zig");
const render = @import("render.zig");

const Rect = ui_gfx.Rect;
const Color = ui_gfx.Color;
const RenderCtx = ui_gfx.RenderCtx;
const Layout = layout.Layout;
const BufFmt = render.BufFmt;

noinline fn fillCapsuleSegment(surf: *ui_gfx.Surface, bar_in: Rect, seg_x: u16, seg_w: u16, dg: ?u8, tint: Color) void {
    if (bar_in.isEmpty() or seg_w == 0) return;
    const r: i32 = @intCast(bar_in.h / 2);
    const sx0: u16 = @max(seg_x, bar_in.x);
    const sx1: u16 = @min(seg_x +| seg_w, bar_in.right());
    if (sx1 <= sx0) return;

    for (0..bar_in.h) |dy_idx| {
        const dy: u16 = @intCast(dy_idx);
        const py = bar_in.y +| dy;
        var dx_cap: u16 = 0;
        if (r > 0) {
            const dist_y: i32 = if (@as(i32, dy) < r) r - @as(i32, dy) - 1 else if (@as(i32, dy) >= @as(i32, bar_in.h) - r) @as(i32, dy) - (@as(i32, bar_in.h) - r) else 0;
            if (dist_y > 0 and dist_y < r) {
                const rad2: u32 = @intCast(r * r - dist_y * dist_y);
                const chord: i32 = @intCast(std.math.sqrt(rad2));
                dx_cap = @intCast(@max(r - chord, 0));
            } else if (dist_y >= r) {
                dx_cap = @intCast(r);
            }
        }
        const row_x0: u16 = @max(sx0, bar_in.x +| dx_cap);
        const row_x1: u16 = @min(sx1, bar_in.right() -| dx_cap);
        if (row_x1 <= row_x0) continue;
        const span = Rect.init(row_x0, py, row_x1 - row_x0, 1);
        if (dg) |g8| {
            ui_gfx.fillRectDither(surf, span, g8);
        } else {
            surf.fillRect(span, tint);
        }
    }
}

pub noinline fn drawStorage(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const sd = lo.storage_sd_card;
    const sd_has_stats = app.storage.sd_mounted and app.storage.stats_valid and app.storage.sd_total_mib > 0;
    const sd_total = app.storage.sd_total_mib;
    const sd_used = @min(app.storage.sdUsedMib(), sd_total);
    const sd_pct: u16 = if (sd_has_stats) @intCast((@as(u64, sd_used) * 1000) / sd_total) else 0;

    ui_gfx.drawCardElevated(ctx.surf, sd, th.radius_card, th.surface, th.border, th.card_elevation);
    ui_gfx.drawIcon(ctx.surf, .storage, sd.x +| 20, sd.y +| 18, 32, th.ink, th.surface);
    const sd_title = if (!app.storage.sd_present)
        "No SD card"
    else if (app.storage.sd_mounted)
        "microSD Storage"
    else
        "microSD Ejected";
    const right_reserve: u16 = if (app.storage.sd_mounted and sd.w > 460) 300 else 188;
    render.txt(ctx, Rect.init(sd.x +| 64, sd.y +| 16, sd.w -| (64 +| right_reserve), 36), .body, sd_title, .left, th.ink, th.surface);
    if (!lo.storage_eject_pill.isEmpty()) {
        if (app.storage.sd_mounted) {
            if (sd.w > 460) {
                const badge_w: u16 = 112;
                const badge_r = Rect.init(lo.storage_eject_pill.x -| (badge_w +| 12), lo.storage_eject_pill.y, badge_w, lo.storage_eject_pill.h);
                render.drawStatusBadge(ctx, badge_r, "Mounted", true);
            }
            render.drawPillBtn(ctx, lo.storage_eject_pill, .caption, "Eject", false, th.bg);
        } else if (app.storage.sd_present) {
            render.drawPillBtn(ctx, lo.storage_eject_pill, .caption, "Remount", true, th.bg);
        } else {
            render.drawStatusBadge(ctx, lo.storage_eject_pill, "Absent", false);
        }
    }

    const sb = lo.storage_sd_bar;
    if (sb.w > 24) {
        const cap_r = sb.h / 2;
        ui_gfx.fillRoundedRect(ctx.surf, sb, cap_r, th.track);
        if (sd_has_stats) {
            const bar_in = sb.inset(1);
            const iw: u64 = bar_in.w;
            const segs = [_]struct { mib: u64, dg: ?u8, tint: Color }{
                .{ .mib = app.storage.sd_books_mib, .dg = null, .tint = th.accent },
                .{ .mib = app.storage.sd_audio_mib, .dg = 64, .tint = Color.blend4(th.accent, th.track, 12) },
                .{ .mib = app.storage.sd_photos_mib, .dg = 108, .tint = Color.blend4(th.accent, th.track, 9) },
                .{ .mib = app.storage.sd_apps_mib, .dg = 144, .tint = Color.blend4(th.accent, th.track, 7) },
                .{ .mib = app.storage.sd_caches_mib, .dg = 176, .tint = Color.blend4(th.accent, th.track, 5) },
                .{ .mib = app.storage.sd_other_mib, .dg = 204, .tint = Color.blend4(th.accent, th.track, 3) },
            };
            var cur_x: u16 = bar_in.x;
            var rem: u64 = iw;
            for (segs) |sg| {
                const sw: u16 = @intCast(@min((sg.mib * iw) / sd_total, rem));
                if (sw > 0) {
                    fillCapsuleSegment(ctx.surf, bar_in, cur_x, sw, sg.dg, sg.tint);
                    cur_x = cur_x +| sw;
                    rem -= sw;
                }
            }
        }
        ui_gfx.strokeRoundedRect(ctx.surf, sb, cap_r, 1, th.border_strong);
    }

    var sdbf: BufFmt = .{};
    if (sd_has_stats) {
        var used_b: [20]u8 = undefined;
        var free_b: [20]u8 = undefined;
        sdbf.str(device.StorageInfo.formatSizeMib(sd_used, &used_b));
        sdbf.str(" Used (");
        sdbf.u32Dec(sd_pct / 10);
        sdbf.str(".");
        sdbf.u32Dec(sd_pct % 10);
        sdbf.str("%) \xC2\xB7 ");
        sdbf.str(device.StorageInfo.formatSizeMib(app.storage.sdFreeMib(), &free_b));
        sdbf.str(" Free");
    } else if (!app.storage.sd_present) {
        sdbf.str("No SD card inserted");
    } else if (!app.storage.sd_mounted) {
        sdbf.str("Card ejected \xC2\xB7 Safe to remove");
    } else {
        sdbf.str("Mounted \xC2\xB7 Volume stats pending");
    }
    render.txt(ctx, Rect.init(sb.x, sb.bottom() +| 12, sb.w, 28), if (lo.compact) .caption else .body, sdbf.slice(), .left, if (sd_has_stats) th.ink else th.muted, th.surface);

    // 7-category breakdown grid: Books, Audio, Photos, Apps (row 1); Caches, Other, Free (row 2)
    if (sb.w >= 260 and sd.h >= 280) {
        const items = [_]struct { lbl: []const u8, mib: u32, dg: ?u8, tint: Color }{
            .{ .lbl = "BOOKS", .mib = app.storage.sd_books_mib, .dg = null, .tint = th.accent },
            .{ .lbl = "AUDIO", .mib = app.storage.sd_audio_mib, .dg = 64, .tint = Color.blend4(th.accent, th.track, 12) },
            .{ .lbl = "PHOTOS", .mib = app.storage.sd_photos_mib, .dg = 108, .tint = Color.blend4(th.accent, th.track, 9) },
            .{ .lbl = "APPS", .mib = app.storage.sd_apps_mib, .dg = 144, .tint = Color.blend4(th.accent, th.track, 7) },
            .{ .lbl = "CACHES", .mib = app.storage.sd_caches_mib, .dg = 176, .tint = Color.blend4(th.accent, th.track, 5) },
            .{ .lbl = "OTHER", .mib = app.storage.sd_other_mib, .dg = 204, .tint = Color.blend4(th.accent, th.track, 3) },
            .{ .lbl = "FREE", .mib = app.storage.sdFreeMib(), .dg = null, .tint = th.track },
        };
        const grid_top: u16 = sb.bottom() +| (if (lo.compact) @as(u16, 48) else 56);
        const grid_h: u16 = sd.bottom() -| (grid_top +| 16);
        const grid_r = Rect.init(sb.x, grid_top, sb.w, grid_h);
        const val_role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
        for (items, 0..) |item, idx| {
            const cell = grid_r.gridCell(4, 2, @intCast(idx % 4), @intCast(idx / 4), 10, 10);
            if (cell.isEmpty() or cell.h < 42) continue;
            const sw_sz: u16 = if (lo.compact) 14 else 18;
            const sw_r = Rect.init(cell.x, cell.y +| 4, sw_sz, sw_sz);
            if (item.dg != null) ui_gfx.fillRectDither(ctx.surf, sw_r, item.dg.?) else ctx.surf.fillRect(sw_r, item.tint);
            ui_gfx.strokeRoundedRect(ctx.surf, sw_r, 3, 1, th.border_strong);
            render.txt(ctx, Rect.init(cell.x +| sw_sz +| 6, cell.y, cell.w -| (sw_sz +| 6), 24), .caption, item.lbl, .left, th.muted, th.surface);
            var vbuf: [20]u8 = undefined;
            const val_s = if (sd_has_stats) device.StorageInfo.formatSizeMib(item.mib, &vbuf) else "--";
            render.txt(ctx, Rect.init(cell.x, cell.y +| (if (lo.compact) @as(u16, 26) else 30), cell.w, 28), val_role, val_s, .left, if (sd_has_stats) th.ink else th.muted, th.surface);
        }
    }

    if (!lo.storage_clear_caches_btn.isEmpty()) {
        const cb = lo.storage_clear_caches_btn;
        const has_caches = app.storage.sd_caches_mib > 0;
        render.drawPillBtn(ctx, cb, if (lo.compact) .caption else .body, "Clear Caches", has_caches, th.bg);
        const msc_r = interaction.storageUsbMscRect(lo);
        if (!msc_r.isEmpty()) {
            render.drawPillBtn(ctx, msc_r, .caption, if (app.storage.usb_msc_active) "USB Drive: ON" else "USB Drive (MSC)", app.storage.usb_msc_active, th.bg);
        }
        const status = app.storageStatusMessage();
        const right_x: u16 = cb.right() +| 16;
        const right_end: u16 = if (!msc_r.isEmpty()) msc_r.x -| 12 else lo.viewport.w -| lo.pad;
        if (right_end > right_x +| 60) {
            const msg_w: u16 = right_end -| right_x;
            if (status.len > 0) {
                render.txt(ctx, Rect.init(right_x, cb.y, msg_w, cb.h), .caption, status, .left, th.ink, th.bg);
            } else {
                var cbuf: [20]u8 = undefined;
                var hbf: BufFmt = .{};
                hbf.str("Caches: ");
                hbf.str(device.StorageInfo.formatSizeMib(app.storage.sd_caches_mib, &cbuf));
                render.txt(ctx, Rect.init(right_x, cb.y, msg_w, cb.h), .caption, hbf.slice(), .left, th.muted, th.bg);
            }
        }
    }

    if (!lo.storage_nor_card.isEmpty()) {
        const nc = lo.storage_nor_card;
        ui_gfx.drawCardElevated(ctx.surf, nc, th.radius_card, th.surface, th.border, th.card_elevation);
        ui_gfx.drawIcon(ctx.surf, .chip, nc.x +| 20, nc.y +| 18, 32, th.ink, th.surface);
        render.txt(ctx, Rect.init(nc.x +| 64, nc.y +| 18, nc.w -| 254, 34), .body, "Octal NOR Flash", .left, th.ink, th.surface);
        if (app.storage.nor_total_mib != null and app.storage.nor_used_mib != null) {
            const nor_total = app.storage.nor_total_mib.?;
            const nor_used = @min(app.storage.nor_used_mib.?, nor_total);
            const nor_pct: u16 = if (nor_total > 0) @intCast((@as(u64, nor_used) * 1000) / nor_total) else 0;
            var nbf: BufFmt = .{};
            nbf.u32Dec(nor_used);
            nbf.str(" / ");
            nbf.u32Dec(nor_total);
            nbf.str(" MiB");
            var fbf: BufFmt = .{};
            fbf.u32Dec(app.storage.norFreeMib() orelse 0);
            fbf.str(" MiB Available for Firmware & Assets");
            render.txt(ctx, Rect.init(nc.right() -| 190, nc.y +| 18, 170, 34), .body, nbf.slice(), .right, th.muted, th.surface);
            render.drawTelemetryBar(ctx, Rect.init(nc.x +| 20, nc.y +| 70, nc.w -| 40, 26), nor_pct, false, null);
            render.txt(ctx, Rect.init(nc.x +| 20, nc.y +| 112, nc.w -| 40, 26), .caption, fbf.slice(), .left, th.muted, th.surface);
        } else {
            var cbf: BufFmt = .{};
            cbf.u32Dec(app.about.nor_mib);
            cbf.str(" MiB");
            render.txt(ctx, Rect.init(nc.right() -| 190, nc.y +| 18, 170, 34), .body, cbf.slice(), .right, th.muted, th.surface);
            render.txt(ctx, Rect.init(nc.x +| 64, nc.y +| 68, nc.w -| 84, 30), .body, "System firmware, fonts & UI assets", .left, th.muted, th.surface);
            render.txt(ctx, Rect.init(nc.x +| 64, nc.y +| 104, nc.w -| 84, 24), .caption, "Managed by dual-bank bootloader", .left, th.muted, th.surface);
        }
    }
}

pub noinline fn drawThermal(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const bn = lo.thermal_banner;
    ui_gfx.drawCardElevated(ctx.surf, bn, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    ui_gfx.drawIcon(ctx.surf, .thermal, bn.x +| 20, bn.y +| 24, 40, th.ink, th.surface);
    render.txt(ctx, Rect.init(bn.x +| 72, bn.y +| 14, bn.w -| 260, 24), .caption, "THERMAL TIER", .left, th.muted, th.surface);
    const tier_lbl = if (app.thermal.tier) |t| t.label() else if (app.thermal.anyValid()) "Normal" else "--";
    render.txt(ctx, Rect.init(bn.x +| 72, bn.y +| 40, bn.w -| 260, 36), .body, tier_lbl, .left, th.ink, th.surface);
    if (bn.w > 340) {
        var pk: [16]u8 = undefined;
        render.txt(ctx, Rect.init(bn.right() -| 200, bn.y +| 20, 180, 52), .display, device.ThermalTelemetry.formatOptTemp(app.thermal.peakTempDc(), app.clock.temp_fahrenheit, &pk), .right, th.ink, th.surface);
    }

    const temps = [_]struct { lbl: []const u8, sub: []const u8, dc: ?i16 }{
        .{ .lbl = "Mainboard", .sub = "Logic & Processor", .dc = app.thermal.board_temp_dc },
        .{ .lbl = "Headphone Amp", .sub = "Output Stage", .dc = app.thermal.amp_temp_dc },
        .{ .lbl = "Display Power", .sub = "Panel Controller", .dc = app.thermal.epd_pmic_temp_dc },
        .{ .lbl = "Battery Pack", .sub = "Cell Thermistor", .dc = app.thermal.battery_temp_dc },
    };
    for (temps, 0..) |row, idx| {
        const cr = lo.thermal_cards[idx];
        if (cr.isEmpty()) continue;
        ui_gfx.drawCardElevated(ctx.surf, cr, th.radius_card, th.bg, th.border, 1);
        render.txt(ctx, Rect.init(cr.x +| 20, cr.y +| 12, cr.w -| 190, 30), .body, row.lbl, .left, th.ink, th.bg);
        if (cr.h >= 92) render.txt(ctx, Rect.init(cr.x +| 20, cr.y +| 42, cr.w -| 190, 22), .caption, row.sub, .left, th.muted, th.bg);
        var tbuf: [16]u8 = undefined;
        render.txt(ctx, Rect.init(cr.right() -| 176, cr.y +| 14, 156, 36), .body, device.ThermalTelemetry.formatOptTemp(row.dc, app.clock.temp_fahrenheit, &tbuf), .right, if (row.dc != null) th.ink else th.muted, th.bg);
        const pm: u16 = if (row.dc) |dc| blk: {
            const clamped_dc: i32 = std.math.clamp(@as(i32, dc), 0, 800);
            break :blk @intCast((@as(u32, @intCast(clamped_dc)) * 1000) / 800);
        } else 0;
        render.drawTelemetryBar(ctx, Rect.init(cr.x +| 20, cr.bottom() -| 30, cr.w -| 40, 18), pm, true, 750);
    }
}

pub noinline fn drawOta(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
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
    var ota_hdr: BufFmt = .{};
    ota_hdr.str(lbl);
    if (app.ota.state == .update_available and app.ota.availableVersion().len > 0) {
        ota_hdr.str(": v");
        ota_hdr.str(app.ota.availableVersion());
        if (app.ota.image_size_kb > 0) {
            ota_hdr.str(" (");
            ota_hdr.u32Dec(app.ota.image_size_kb);
            ota_hdr.str(" KB)");
        }
    }
    render.txt(ctx, Rect.init(sc.x +| 64, sc.y +| 12, sc.w -| 84, 34), .body, ota_hdr.slice(), .left, th.ink, th.surface);
    if (app.ota.state == .failed and app.ota.last_error != .none) {
        render.txt(ctx, Rect.init(sc.x +| 64, sc.y +| 44, sc.w -| 84, 22), .caption, app.ota.last_error.label(), .left, th.ink_soft, th.surface);
    }
    render.drawTelemetryBar(ctx, Rect.init(sc.x +| 20, sc.y +| 74, sc.w -| 40, 24), @as(u16, @min(app.ota.download_pct, 100)) * 10, true, null);

    if (app.ota.last_error != .none) {
        render.txt(ctx, Rect.init(sc.x +| 20, sc.bottom() -| 30, sc.w -| 40, 24), .caption, app.ota.last_error.label(), .left, th.danger, th.surface);
    } else if (app.ota.availableVersion().len > 0) {
        var vbf: BufFmt = .{};
        vbf.str("Available: v");
        vbf.str(app.ota.availableVersion());
        if (app.ota.image_size_kb > 0) {
            vbf.str(" (");
            vbf.u32Dec(app.ota.image_size_kb);
            vbf.str(" KB)");
        }
        render.txt(ctx, Rect.init(sc.x +| 20, sc.bottom() -| 30, sc.w -| 40, 24), .caption, vbf.slice(), .left, th.ink_soft, th.surface);
    }
    if (!lo.ota_action_btn.isEmpty()) {
        const btn_lbl = switch (app.ota.state) {
            .update_available => "Download & Apply",
            .ready_to_reboot => "Reboot & Swap",
            else => "Check / Apply",
        };
        render.drawPillBtn(ctx, lo.ota_action_btn, .body, btn_lbl, true, th.bg);
    }
    const dfu_r = interaction.otaUsbDfuRect(lo);
    if (!dfu_r.isEmpty()) {
        render.drawPillBtn(ctx, dfu_r, .caption, "USB DFU Recovery", false, th.bg);
    }

    if (!lo.ota_safety_card.isEmpty()) {
        const sf = lo.ota_safety_card;
        const inner = sf.insetXY(24, 20);
        ui_gfx.drawCardElevated(ctx.surf, sf, th.radius_card, th.bg, th.border, 1);
        render.txt(ctx, Rect.init(inner.x, inner.y, inner.w, 24), .caption, "DUAL-BANK OTA SAFETY", .left, th.muted, th.bg);
        ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 30, inner.w, th.border, false);
        render.txt(ctx, Rect.init(inner.x, inner.y +| 44, inner.w, 30), .body, if (app.about.active_slot == .bank_a) "Active Slot: Bank A" else "Active Slot: Bank B", .left, th.ink, th.bg);
        render.txt(ctx, Rect.init(inner.x, inner.y +| 86, inner.w, 30), .body, "Verification: Ed25519 Signed Manifest", .left, th.muted, th.bg);
        const guard_s = if (app.power.allowsOtaUpdate())
            "Battery Guard: OK (>= 20% or Charging)"
        else if (app.power.soc_pct == null)
            "Battery Guard: Awaiting battery telemetry"
        else
            "Battery Guard: Blocked (< 20%)";
        render.txt(ctx, Rect.init(inner.x, inner.y +| 128, inner.w, 30), .body, guard_s, .left, th.ink, th.bg);
    }
}

pub noinline fn drawAbout(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const pc = lo.about_plate_card;
    ui_gfx.drawCardElevated(ctx.surf, pc, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    ui_gfx.drawIcon(ctx.surf, .info, pc.x +| 20, pc.y +| 24, 36, th.ink, th.surface);
    render.txt(ctx, Rect.init(pc.x +| 70, pc.y +| 20, pc.w -| 220, 38), .heading, app.about.board_name, .left, th.ink, th.surface);
    var sbf: BufFmt = .{};
    sbf.str("SDRAM ");
    sbf.u32Dec(app.about.sdram_mib);
    sbf.str(" MiB \xC2\xB7 Octal NOR ");
    sbf.u32Dec(app.about.nor_mib);
    sbf.str(" MiB");
    render.txt(ctx, Rect.init(pc.x +| 70, pc.y +| 68, pc.w -| 96, 28), .body, sbf.slice(), .left, th.muted, th.surface);
    render.txt(ctx, Rect.init(pc.x +| 70, pc.y +| 104, pc.w -| 96, 24), .caption, "ED060KHE 1072x1448 \xC2\xB7 300 PPI \xC2\xB7 16-Gray", .left, th.muted, th.surface);
    if (pc.w > 360) render.drawPillBtn(ctx, Rect.init(pc.right() -| 152, pc.y +| 20, 132, 36), .caption, if (app.about.active_slot == .bank_a) "BANK A" else "BANK B", true, th.surface);

    if (!lo.about_fw_card.isEmpty()) {
        const fc = lo.about_fw_card;
        const inner = fc.insetXY(if (lo.compact) @as(u16, 16) else 24, if (lo.compact) @as(u16, 12) else 18);
        const hw = inner.w / 2;
        ui_gfx.drawCardElevated(ctx.surf, fc, th.radius_card, th.bg, th.border, 1);
        render.txt(ctx, Rect.init(inner.x, inner.y, inner.w, 22), .caption, "SYSTEM & FIRMWARE", .left, th.muted, th.bg);
        var up_buf: [32]u8 = undefined;
        var clk_buf: [48]u8 = undefined;
        const rows = [_]struct { lbl: []const u8, ver: []const u8 }{
            .{ .lbl = "Main OS Firmware", .ver = app.about.firmware_ver },
            .{ .lbl = "ESP32-C6 Wi-Fi Link", .ver = app.about.c6_fw_ver orelse "--" },
            .{ .lbl = "FSC-BT1058 Bluetooth", .ver = app.about.bt_fw_ver orelse "--" },
            .{ .lbl = "XMOS XU316 USB Audio", .ver = app.about.xu316_fw_ver orelse "--" },
            .{ .lbl = "Uptime", .ver = system.AboutInfo.formatUptime(app.about.uptime_s, &up_buf) },
            .{ .lbl = "RTC Clock", .ver = app.clock.formatDateTime(&clk_buf) },
        };
        const row_pitch: u16 = if (lo.compact) 30 else 48;
        const row_role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
        const row_top_off: u16 = if (lo.compact) 26 else 32;
        for (rows, 0..) |row, idx| {
            const ry: u16 = inner.y +| row_top_off +| @as(u16, @intCast(idx)) *| row_pitch;
            if (ry +| 24 > fc.bottom()) break;
            ui_gfx.drawRule(ctx.surf, inner.x, ry, inner.w, th.border, false);
            const row_h: u16 = row_pitch -| 6;
            const lw: u16 = if (lo.compact) (inner.w * 42) / 100 else hw;
            render.txt(ctx, Rect.init(inner.x, ry +| 4, lw, row_h), row_role, row.lbl, .left, th.ink, th.bg);
            render.txt(ctx, Rect.init(inner.x +| lw, ry +| 4, inner.w -| lw, row_h), row_role, row.ver, .right, th.ink, th.bg);
        }
    }

    if (!lo.about_controls_card.isEmpty()) {
        const cc = lo.about_controls_card;
        const inner = cc.insetXY(if (lo.compact) @as(u16, 16) else 24, if (lo.compact) @as(u16, 12) else 18);
        ui_gfx.drawCardElevated(ctx.surf, cc, th.radius_card, th.surface, th.border, 1);
        const hdr_lbl = if (lo.compact) "CONTROLS & CHORDS" else "CONTROLS & CHORDS (6 RIGHT-EDGE BUTTONS)";
        render.txt(ctx, Rect.init(inner.x, inner.y, inner.w, 22), .caption, hdr_lbl, .left, th.muted, th.surface);

        const legend_rows = [_]struct { key: []const u8, desc: []const u8 }{
            .{ .key = "Power", .desc = "Short: Sleep/Wake \xC2\xB7 Hold 1.5s: Quick Controls" },
            .{ .key = "Vol + / Vol -", .desc = "Adjust Volume" },
            .{ .key = "Page Prev / Next", .desc = "Short: Turn Page \xC2\xB7 Hold: Chapter / +/-10p" },
            .{ .key = "Cam Shutter", .desc = "Short: Snap \xC2\xB7 Hold: Camera" },
            .{ .key = "PAGE_PREV + PAGE_NEXT", .desc = "Clean Refresh (GC16)" },
            .{ .key = "VOL+ + VOL-", .desc = "Pocket Play / Pause" },
            .{ .key = "Status Bar", .desc = "Tap / Swipe Down: Quick Controls" },
        };
        const row_top: u16 = inner.y +| (if (lo.compact) @as(u16, 26) else 34);
        const avail_h: u16 = inner.bottom() -| row_top;
        const pitch: u16 = @max(@as(u16, @intCast(avail_h / legend_rows.len)), 28);
        const key_w: u16 = if (lo.compact) (inner.w * 40) / 100 else (inner.w * 36) / 100;
        const key_role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
        for (legend_rows, 0..) |lr, idx| {
            const ry: u16 = row_top +| @as(u16, @intCast(idx)) *| pitch;
            if (ry +| 24 > cc.bottom()) break;
            ui_gfx.drawRule(ctx.surf, inner.x, ry, inner.w, th.border, false);
            const rh: u16 = pitch -| 4;
            render.txt(ctx, Rect.init(inner.x, ry +| 3, key_w, rh), key_role, lr.key, .left, th.ink, th.surface);
            render.txt(ctx, Rect.init(inner.x +| key_w +| 8, ry +| 3, inner.w -| (key_w +| 8), rh), .caption, lr.desc, .right, th.muted, th.surface);
        }
    }

    if (app.notice.isActive() and !lo.about_notice_card.isEmpty()) {
        const nc = lo.about_notice_card;
        const inner = nc.insetXY(20, 14);
        ui_gfx.drawCardElevated(ctx.surf, nc, th.radius_card, th.surface, th.border_strong, 2);
        ui_gfx.strokeRoundedRect(ctx.surf, nc, th.radius_card, 2, th.border_strong);
        const title = if (app.notice.safe_mode) "SAFE MODE ACTIVE" else "SYSTEM FAULT NOTICE";
        render.txt(ctx, Rect.init(inner.x, inner.y, inner.w, 28), .body, title, .left, th.ink, th.surface);
        var nbf: BufFmt = .{};
        if (app.notice.reason().len > 0) {
            nbf.str(app.notice.reason());
        } else {
            nbf.str("Recovered from unexpected hardware/system fault");
        }
        if (app.notice.fault_count > 0) {
            nbf.str(" (");
            nbf.u32Dec(app.notice.fault_count);
            nbf.str(" faults)");
        }
        render.txt(ctx, Rect.init(inner.x, inner.y +| 36, inner.w, 28), .caption, nbf.slice(), .left, th.muted, th.surface);
    }
}

pub noinline fn drawFactoryReset(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    render.txt(ctx, lo.reset_desc, .body, "Erase user settings, Wi-Fi credentials, and pairing keys", .left, th.muted, th.bg);

    const kc = lo.reset_keep_sd_card;
    const toggle_locked = app.reset.stage == .final_confirmation or app.reset.stage == .erasing;
    ui_gfx.drawCardElevated(ctx.surf, kc, th.radius_card, th.surface, th.border, 1);
    render.txt(
        ctx,
        Rect.init(kc.x +| 20, kc.y +| 8, kc.w -| 140, 30),
        .body,
        "Keep microSD Media",
        .left,
        if (toggle_locked) th.muted else th.ink,
        th.surface,
    );
    if (toggle_locked) {
        render.txt(ctx, Rect.init(kc.x +| 20, kc.y +| 38, kc.w -| 140, 20), .caption, "Locked during final confirmation", .left, th.muted, th.surface);
    }
    if (!lo.reset_keep_sd_toggle.isEmpty()) {
        ui_gfx.drawToggle(ctx.surf, lo.reset_keep_sd_toggle.x, lo.reset_keep_sd_toggle.y, app.reset.keep_sd_media, if (toggle_locked) th.muted else th.accent, th.surface);
    }

    const modal_open = app.reset.stage == .warning_prompt or app.reset.stage == .final_confirmation or app.reset.stage == .unavailable;
    if (!modal_open and !lo.reset_action_btn.isEmpty()) {
        ui_gfx.chrome.drawDangerBadge(ctx, lo.reset_action_btn, "Begin Factory Reset");
    }

    if (modal_open and !lo.reset_modal.isEmpty()) {
        const mr = lo.reset_modal;
        const prompt = switch (app.reset.stage) {
            .warning_prompt => "PROCEED TO FACTORY RESET?",
            .final_confirmation => "FINAL CONFIRM: ERASE NOW?",
            .unavailable => "RESET UNAVAILABLE",
            else => "",
        };
        const sub = if (app.reset.stage == .unavailable)
            "Reset could not run here. Reboot to recovery or retry with SD mounted."
        else if (app.reset.keep_sd_media)
            "Settings, Wi-Fi, and BT keys will be erased; SD media preserved."
        else
            "WARNING: All internal settings AND microSD media will be wiped!";
        ui_gfx.chrome.drawDangerModalFrame(ctx, mr, prompt, sub);
        if (!lo.reset_modal_cancel.isEmpty() and !lo.reset_modal_confirm.isEmpty()) {
            render.drawPillBtn(ctx, lo.reset_modal_cancel, .caption, "Cancel", false, th.bg);
            const confirm_lbl = switch (app.reset.stage) {
                .warning_prompt => "Continue",
                .final_confirmation => "Erase Now",
                else => "Dismiss",
            };
            render.drawPillBtn(ctx, lo.reset_modal_confirm, .caption, confirm_lbl, true, th.bg);
        }
    }
}

test "render_details draws Storage, Thermal, OTA, About, and Factory Reset across viewports with zero OOB" {
    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 480, .h = 800 },
        .{ .w = 1072, .h = 1408 },
    };
    const th = ui_gfx.Theme.epaper_light;

    // 1. Default/unpolled honest states across both viewports.
    var empty_app = settings_app.SettingsApp.init();
    for (viewports) |vp| {
        const lo = Layout.compute(vp.w, vp.h);
        var surf = ui_gfx.Surface.headless(vp.w, vp.h, .gray4);
        const ctx = RenderCtx{ .surf = &surf, .theme = &th };

        drawStorage(&empty_app, ctx, &lo);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        drawThermal(&empty_app, ctx, &lo);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        drawOta(&empty_app, ctx, &lo);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        drawAbout(&empty_app, ctx, &lo);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        drawFactoryReset(&empty_app, ctx, &lo);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }

    // 2. Populated telemetry, active OTA states, and Factory Reset modal stages.
    var full_app = settings_app.SettingsApp.init();
    full_app.storage = .{
        .sd_present = true,
        .sd_mounted = true,
        .stats_valid = true,
        .sd_total_mib = 65_536,
        .sd_books_mib = 2_048,
        .sd_audio_mib = 18_432,
        .sd_photos_mib = 512,
        .sd_apps_mib = 128,
        .sd_caches_mib = 320,
        .sd_other_mib = 256,
        .nor_total_mib = 64,
        .nor_used_mib = 24,
    };
    full_app.thermal = .{
        .board_temp_dc = 385,
        .amp_temp_dc = 512,
        .epd_pmic_temp_dc = 340,
        .battery_temp_dc = 290,
        .tier = .warm_throttle,
    };
    full_app.power.soc_pct = 75;
    full_app.about.active_slot = .bank_b;
    full_app.about.c6_fw_ver = "1.2.3";
    full_app.about.bt_fw_ver = "2.0.1";
    full_app.about.xu316_fw_ver = "3.4.0";
    full_app.about.uptime_s = 7_542;
    full_app.clock = .{ .year = 2026, .month = 12, .day = 30, .hour = 14, .minute = 30, .tz_offset_min = -480, .rtc_synced = true };
    full_app.notice.safe_mode = true;
    full_app.notice.fault_count = 1;
    full_app.notice.setReason("Recovered from brownout");

    const ota_states = [_]@FieldType(@TypeOf(full_app.ota), "state"){
        .idle, .checking, .up_to_date, .update_available, .downloading, .verifying_signature, .ready_to_reboot, .rebooting, .failed,
    };
    const reset_stages = [_]@FieldType(@TypeOf(full_app.reset), "stage"){
        .idle, .warning_prompt, .final_confirmation, .unavailable,
    };

    for (viewports) |vp| {
        const lo = Layout.compute(vp.w, vp.h);
        var surf = ui_gfx.Surface.headless(vp.w, vp.h, .gray4);
        const ctx = RenderCtx{ .surf = &surf, .theme = &th };

        drawStorage(&full_app, ctx, &lo);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        drawThermal(&full_app, ctx, &lo);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        drawAbout(&full_app, ctx, &lo);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

        for (ota_states) |st| {
            full_app.ota.state = st;
            full_app.ota.download_pct = 62;
            drawOta(&full_app, ctx, &lo);
            try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        }

        for (reset_stages) |stage| {
            full_app.reset.stage = stage;
            drawFactoryReset(&full_app, ctx, &lo);
            try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        }
    }

    // 3. Real pixel framebuffer renders distinct output for absent vs populated Storage.
    var fb: [(480 * 800) / 2]u8 = undefined;
    var px_surf = ui_gfx.Surface.init(480, 800, &fb, .gray4);
    const px_ctx = RenderCtx{ .surf = &px_surf, .theme = &th };
    const lo_sm = Layout.compute(480, 800);
    px_surf.clear(th.bg);
    drawStorage(&empty_app, px_ctx, &lo_sm);
    const crc_empty = px_surf.crc32();
    try std.testing.expectEqual(@as(u32, 0), px_surf.oob_writes);

    px_surf.clear(th.bg);
    drawStorage(&full_app, px_ctx, &lo_sm);
    try std.testing.expectEqual(@as(u32, 0), px_surf.oob_writes);
    try std.testing.expect(crc_empty != px_surf.crc32());
}
