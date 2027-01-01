//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Wi-Fi and Bluetooth section renderers extracted from `render.zig`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_app = @import("app.zig");
const interaction = @import("interaction.zig");
const layout = @import("layout.zig");
const render = @import("render.zig");

const Rect = ui_gfx.Rect;
const Color = ui_gfx.Color;
const RenderCtx = ui_gfx.RenderCtx;
const Layout = layout.Layout;
const BufFmt = render.BufFmt;
const txt = render.txt;
const drawPillBtn = render.drawPillBtn;
const drawStatusBadge = render.drawStatusBadge;

fn drawVerticalScrollbar(ctx: RenderCtx, track: Rect, offset: usize, visible: usize, total: usize) void {
    if (track.isEmpty() or track.w < 4 or track.h < 24 or total <= visible or visible == 0) return;
    const th = ctx.theme;
    const rad = track.w / 2;
    ui_gfx.fillRoundedRect(ctx.surf, track, rad, th.track);
    const thumb_h: u16 = @max(@as(u16, @intCast((@as(u32, track.h) * @as(u32, @intCast(visible))) / @as(u32, @intCast(total)))), 24);
    const travel: u16 = track.h -| thumb_h;
    const max_off = total - visible;
    const clamped_off = @min(offset, max_off);
    const thumb_y: u16 = track.y +| @as(u16, @intCast((@as(u32, travel) * @as(u32, @intCast(clamped_off))) / @as(u32, @intCast(max_off))));
    ui_gfx.fillRoundedRect(ctx.surf, Rect.init(track.x, thumb_y, track.w, thumb_h), rad, th.accent);
}

pub noinline fn drawWifi(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const tc = lo.wifi_toggle_card;
    const scan_r = interaction.wifiScanBtnRect(lo);
    const cc_r = interaction.wifiCountryBtnRect(lo);
    ui_gfx.drawCardElevated(ctx.surf, tc, th.radius_card, th.surface, th.border, 1);
    ui_gfx.drawWifiIcon(ctx.surf, tc.x +| 16, tc.y +| 18, 32, app.wifi.connectedSignalBars(), th.ink, th.surface);
    const wifi_title_end: u16 = if (!cc_r.isEmpty())
        cc_r.x -| 8
    else if (app.wifi.enabled and !scan_r.isEmpty())
        scan_r.x -| 8
    else
        lo.wifi_toggle.x -| 12;
    txt(ctx, Rect.init(tc.x +| 60, tc.y, wifi_title_end -| (tc.x +| 60), tc.h), .body, "Wi-Fi", .left, th.ink, th.surface);
    if (!cc_r.isEmpty()) {
        var cc_bf: BufFmt = .{};
        cc_bf.str("Reg: ");
        cc_bf.str(app.wifi.countryCode());
        drawPillBtn(ctx, cc_r, .caption, cc_bf.slice(), false, th.surface);
    }
    if (app.wifi.enabled and !scan_r.isEmpty()) {
        drawPillBtn(ctx, scan_r, .caption, if (app.wifi.state == .scanning) "Scanning" else "Scan", app.wifi.state == .scanning, th.surface);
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
    const is_conn_st = app.wifi.state == .connected;
    const badge_w: u16 = @min(ui_gfx.measureText(ctx.font(.caption), st_lbl) +| (if (is_conn_st) @as(u16, 44) else 28), sc.w -| 28);
    drawStatusBadge(ctx, Rect.init(sc.x +| 14, sc.y +| 12, badge_w, 32), st_lbl, is_conn_st);
    if (sc.w > badge_w + 140) {
        var ibf: BufFmt = .{};
        if (is_conn_st) {
            if (app.wifi.connectedSsid().len > 0) ibf.str(app.wifi.connectedSsid());
            if (app.wifi.link_rate_mbps) |mbps| {
                if (ibf.len > 0) ibf.str(" \xC2\xB7 ");
                ibf.u32Dec(mbps);
                ibf.str(" Mbps");
            } else if (app.wifi.ipv4().len > 0) {
                if (ibf.len > 0) ibf.str(" \xC2\xB7 ");
                ibf.str(app.wifi.ipv4());
            }
        } else {
            ibf.str("Not connected");
        }
        const rx = sc.x +| 24 +| badge_w;
        txt(ctx, Rect.init(rx, sc.y, sc.right() -| (rx +| 16), sc.h), if (lo.compact) .caption else .body, ibf.slice(), .right, th.muted, th.bg);
    }

    if (!lo.wifi_section_label.isEmpty()) {
        txt(ctx, lo.wifi_section_label, .caption, "AVAILABLE NETWORKS", .left, th.muted, th.bg);
    }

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
    } else {
        const vis_rows = lo.wifiVisibleRows();
        const max_off: usize = if (vis_rows > 0 and app.wifi.ap_count > vis_rows) app.wifi.ap_count - vis_rows else 0;
        const start: usize = @min(app.wifi.scroll_offset, max_off);
        var vis: usize = 0;
        while (vis < vis_rows and start + vis < app.wifi.ap_count) : (vis += 1) {
            const i = start + vis;
            const rr = lo.wifiApRow(vis);
            if (rr.isEmpty()) break;
            const ap = &app.wifi.aps[i];
            const is_conn = is_conn_st and std.mem.eql(u8, ap.ssid(), app.wifi.connectedSsid());
            const sel = (i == app.wifi.selected_index);
            const row_bg = if (is_conn) th.surface else th.bg;
            ui_gfx.drawCardElevated(ctx.surf, rr, th.radius_card, row_bg, if (is_conn or sel) th.border_strong else th.border, if (is_conn) th.card_elevation else 1);

            // Graphical 4-bar signal strength indicator on left
            drawSignalBars(ctx, rr.x +| 16, rr.y +| (rr.h -| 21) / 2, ap.signalBars());

            const act_r = interaction.wifiApActionRect(rr);
            const forget_r = if (ap.saved or is_conn) interaction.wifiApForgetRect(rr) else Rect{};
            const right_edge: u16 = if (!forget_r.isEmpty())
                forget_r.x -| 10
            else if (!act_r.isEmpty())
                act_r.x -| 10
            else
                rr.right() -| 14;
            const txt_x: u16 = rr.x +| 56;
            const txt_w: u16 = right_edge -| txt_x;
            txt(ctx, Rect.init(txt_x, rr.y +| 8, txt_w, 32), .body, ap.ssid(), .left, th.ink, row_bg);

            var rbf: BufFmt = .{};
            rbf.str(ap.signalQualityLabel());
            rbf.str(" \xC2\xB7 ");
            rbf.str(ap.security.label());
            if (is_conn) {
                rbf.str(" \xC2\xB7 Connected");
            } else if (ap.saved) {
                rbf.str(" \xC2\xB7 Saved");
            }
            txt(ctx, Rect.init(txt_x, rr.y +| 40, txt_w, 24), .caption, rbf.slice(), .left, th.muted, row_bg);

            if (!forget_r.isEmpty()) {
                drawPillBtn(ctx, forget_r, .caption, "Forget", false, row_bg);
            }
            if (!act_r.isEmpty()) {
                const pill_lbl = if (is_conn) "Disconnect" else "Connect";
                drawPillBtn(ctx, act_r, .caption, pill_lbl, !is_conn, row_bg);
            }
        }

        if (vis_rows > 0 and app.wifi.ap_count > vis_rows) {
            drawVerticalScrollbar(ctx, lo.wifi_scrollbar, start, vis_rows, app.wifi.ap_count);
            if (!lo.wifi_prev_btn.isEmpty() and !lo.wifi_next_btn.isEmpty()) {
                const can_prev = start > 0;
                const can_next = start + vis_rows < app.wifi.ap_count;
                drawPillBtn(ctx, lo.wifi_prev_btn, .caption, "< Prev", can_prev, th.bg);
                drawPillBtn(ctx, lo.wifi_next_btn, .caption, "Next >", can_next, th.bg);
                if (!lo.wifi_page_label.isEmpty()) {
                    const total_pages = (app.wifi.ap_count + vis_rows - 1) / vis_rows;
                    const cur_page = @min((start / vis_rows) + 1, total_pages);
                    var pbf: BufFmt = .{};
                    pbf.str("Page ");
                    pbf.u32Dec(@intCast(cur_page));
                    pbf.str(" / ");
                    pbf.u32Dec(@intCast(total_pages));
                    txt(ctx, lo.wifi_page_label, .caption, pbf.slice(), .center, th.muted, th.bg);
                }
            }
        }
    }

    if (app.wifi_kb_open) {
        const kb_bounds = interaction.wifiKeyboardBounds(lo);
        const banner_h: u16 = if (lo.compact) 46 else 56;
        const banner_y: u16 = kb_bounds.y -| banner_h;
        if (!th.no_dither and banner_y > lo.header.bottom()) {
            ui_gfx.fillRectSoftTint(ctx.surf, Rect.init(0, lo.header.bottom(), lo.viewport.w, banner_y -| lo.header.bottom()), th.isDark());
        }
        const banner_r = Rect.init(0, banner_y, lo.viewport.w, banner_h).clamp(lo.viewport.w, lo.viewport.h);
        if (!banner_r.isEmpty()) {
            ctx.surf.fillRect(banner_r, th.surface);
            ui_gfx.drawRule(ctx.surf, 0, banner_r.y, banner_r.w, th.border_strong, false);
            ui_gfx.drawRule(ctx.surf, 0, banner_r.bottom() -| 1, banner_r.w, th.border_strong, false);
            var hbf: BufFmt = .{};
            hbf.str("Connect to ");
            if (app.wifi.selectedAp()) |sel_ap| {
                hbf.str(sel_ap.ssid());
                hbf.str(" (");
                hbf.str(sel_ap.security.label());
                hbf.str(")");
            } else {
                hbf.str("Wi-Fi");
            }
            if (app.wifi_kb_error) |err_msg| {
                const half = banner_r.w / 2;
                txt(ctx, Rect.init(lo.pad, banner_r.y, half -| lo.pad, banner_r.h), .caption, hbf.slice(), .left, th.ink, th.surface);
                txt(ctx, Rect.init(half, banner_r.y, banner_r.w -| (half +| lo.pad), banner_r.h), .caption, err_msg, .right, th.ink, th.surface);
            } else {
                txt(ctx, Rect.init(lo.pad, banner_r.y, banner_r.w -| (lo.pad * 2), banner_r.h), if (lo.compact) .caption else .body, hbf.slice(), .left, th.ink, th.surface);
            }
        }
        app.wifi_kb.draw(ctx, kb_bounds);
    }
}

fn drawSignalBars(ctx: RenderCtx, x: u16, y: u16, bars: u8) void {
    const th = ctx.theme;
    for (0..4) |b_idx| {
        const b: u8 = @intCast(b_idx);
        const bh: u16 = 6 + @as(u16, b) * 5;
        const bx: u16 = x +| @as(u16, b) * 7;
        const by: u16 = y +| (21 -| bh);
        const c = if (b < bars) th.ink else th.track;
        ui_gfx.fillRoundedRect(ctx.surf, Rect.init(bx, by, 5, bh), 1, c);
    }
}

pub noinline fn drawBluetooth(app: *const settings_app.SettingsApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const tc = lo.bt_toggle_card;
    const scan_r = interaction.btScanBtnRect(lo);
    const codec_card = interaction.btCodecCardRect(lo, app.bt.device_count);
    ui_gfx.drawCardElevated(ctx.surf, tc, th.radius_card, th.surface, th.border, 1);
    ui_gfx.drawIcon(ctx.surf, .bluetooth, tc.x +| 16, tc.y +| 18, 32, th.ink, th.surface);
    const bt_title_end: u16 = if (app.bt.enabled and !scan_r.isEmpty()) scan_r.x -| 8 else lo.bt_toggle.x -| 12;
    txt(ctx, Rect.init(tc.x +| 60, tc.y, bt_title_end -| (tc.x +| 60), tc.h), .body, if (lo.compact) "Bluetooth" else "Bluetooth Audio", .left, th.ink, th.surface);
    if (app.bt.enabled and !scan_r.isEmpty()) {
        const scan_lbl = if (app.bt.starting) "BT starting..." else if (app.bt.discovering) "Scanning" else "Scan";
        drawPillBtn(ctx, scan_r, .caption, scan_lbl, app.bt.discovering or app.bt.starting, th.surface);
    }
    if (!lo.bt_toggle.isEmpty()) ui_gfx.drawToggle(ctx.surf, lo.bt_toggle.x, lo.bt_toggle.y, app.bt.enabled, th.accent, th.surface);

    if (!lo.bt_section_label.isEmpty()) {
        txt(ctx, lo.bt_section_label, .caption, "DEVICES", .left, th.muted, th.bg);
    }

    if (app.bt.device_count == 0) {
        const er = lo.btDeviceRow(0);
        if (!er.isEmpty() and (codec_card.isEmpty() or er.bottom() +| 12 <= codec_card.y)) {
            ui_gfx.drawCardElevated(ctx.surf, er, th.radius_card, th.bg, th.border, 0);
            const msg = if (!app.bt.enabled)
                "Bluetooth is off"
            else if (app.bt.starting)
                "Initializing Bluetooth radio..."
            else if (app.bt.discovering)
                "Searching for devices..."
            else
                "No paired devices";
            txt(ctx, er.insetXY(20, 0), .body, msg, .center, th.muted, th.bg);
        }
    } else {
        const vis_rows = interaction.btVisibleRows(lo, app.bt.device_count);
        const max_off: usize = if (vis_rows > 0 and app.bt.device_count > vis_rows) app.bt.device_count - vis_rows else 0;
        const start: usize = @min(app.bt.scroll_offset, max_off);
        if (vis_rows > 0 and app.bt.device_count > vis_rows) {
            if (!lo.bt_prev_btn.isEmpty() and !lo.bt_next_btn.isEmpty()) {
                drawPillBtn(ctx, lo.bt_prev_btn, .caption, "< Prev", start > 0, th.bg);
                drawPillBtn(ctx, lo.bt_next_btn, .caption, "Next >", start + vis_rows < app.bt.device_count, th.bg);
            }
            drawVerticalScrollbar(ctx, lo.bt_scrollbar, start, vis_rows, app.bt.device_count);
        }
        var vis: usize = 0;
        while (vis < vis_rows and start + vis < app.bt.device_count) : (vis += 1) {
            const i = start + vis;
            const rr = lo.btDeviceRow(vis);
            if (rr.isEmpty()) break;
            if (!codec_card.isEmpty() and rr.bottom() +| 12 > codec_card.y) break;
            const dev = &app.bt.devices[i];
            const conn = (dev.state == .connected);
            const row_bg = if (conn) th.surface else th.bg;
            ui_gfx.drawCardElevated(ctx.surf, rr, th.radius_card, row_bg, if (conn) th.border_strong else th.border, if (conn) th.card_elevation else 1);
            ui_gfx.drawIcon(ctx.surf, .bluetooth, rr.x +| 16, rr.y +| (rr.h -| 30) / 2, 30, th.ink, row_bg);
            const act_r = interaction.btDeviceActionRect(rr);
            const unpair_r = if (dev.state == .paired or dev.state == .connected) interaction.btDeviceUnpairRect(rr) else Rect{};
            const right_edge: u16 = if (!unpair_r.isEmpty())
                unpair_r.x -| 10
            else if (!act_r.isEmpty())
                act_r.x -| 10
            else
                rr.right() -| 14;
            const txt_w = right_edge -| (rr.x +| 60);
            txt(ctx, Rect.init(rr.x +| 60, rr.y +| 8, txt_w, 32), .body, dev.name(), .left, th.ink, row_bg);
            var cbf: BufFmt = .{};
            if (app.clock.simple_mode) {
                cbf.str(switch (dev.state) {
                    .connected => "Connected",
                    .pairing => "Pairing...",
                    .paired => "Paired",
                    .discovered => "Available",
                });
                if (conn) {
                    cbf.str(" \xC2\xB7 ");
                    cbf.str(dev.preferred_codec.label());
                }
                if (dev.battery_pct) |bp| {
                    cbf.str(" \xC2\xB7 Battery ");
                    cbf.u32Dec(@min(bp, 100));
                    cbf.str("%");
                }
            } else {
                if (conn) {
                    cbf.str(dev.preferred_codec.label());
                    if (dev.bitrate_kbps) |kbps| {
                        cbf.str(" ");
                        cbf.u32Dec(kbps);
                        cbf.str("k");
                    }
                }
                if (dev.rssi_dbm) |r| {
                    if (cbf.len > 0) cbf.str(" \xC2\xB7 ");
                    cbf.i32Dec(r);
                    cbf.str(" dBm");
                } else if (!conn) {
                    cbf.str(if (dev.state == .paired) "Paired" else "Available");
                }
                if (dev.snr_db) |snr| {
                    if (cbf.len > 0) cbf.str(" \xC2\xB7 ");
                    cbf.str("SNR ");
                    cbf.u32Dec(snr);
                    cbf.str(" dB");
                }
                if (dev.link_quality_pct) |lq| {
                    if (cbf.len > 0) cbf.str(" \xC2\xB7 ");
                    cbf.str("LQ ");
                    cbf.u32Dec(lq);
                    cbf.str("%");
                }
                if (dev.battery_pct) |bp| {
                    if (cbf.len > 0) cbf.str(" \xC2\xB7 ");
                    cbf.str("Bat ");
                    cbf.u32Dec(@min(bp, 100));
                    cbf.str("%");
                }
            }
            txt(ctx, Rect.init(rr.x +| 60, rr.y +| 40, txt_w, 24), .caption, cbf.slice(), .left, th.muted, row_bg);
            if (!unpair_r.isEmpty()) {
                drawPillBtn(ctx, unpair_r, .caption, "Unpair", false, row_bg);
            }
            if (!act_r.isEmpty()) {
                const st_lbl = switch (dev.state) {
                    .connected => "Disconnect",
                    .pairing => "Pairing...",
                    .paired, .discovered => "Connect",
                };
                drawPillBtn(ctx, act_r, .caption, st_lbl, !conn, row_bg);
            }
        }
    }

    if (!codec_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, codec_card, th.radius_card, th.surface, th.border, 1);
        const pad_x: u16 = if (lo.compact) 12 else 16;
        txt(ctx, Rect.init(codec_card.x +| pad_x, codec_card.y +| 10, codec_card.w / 2, 24), .caption, "AUDIO CODEC", .left, th.muted, th.surface);
        if (app.bt.active_codec == .ldac) {
            const br_r = interaction.btLdacBitrateRect(lo, app.bt.device_count);
            if (!br_r.isEmpty()) {
                var br_bf: BufFmt = .{};
                br_bf.str("LDAC: ");
                br_bf.str(app.bt.ldac_bitrate.label());
                drawPillBtn(ctx, br_r, .caption, br_bf.slice(), false, th.surface);
            }
        } else {
            txt(ctx, Rect.init(codec_card.x +| codec_card.w / 2, codec_card.y +| 10, codec_card.w / 2 -| pad_x, 24), .caption, app.bt.active_codec.label(), .right, th.ink, th.surface);
        }
        for (interaction.bt_codecs, 0..) |codec, c_idx| {
            const pr = interaction.btCodecPillRect(lo, app.bt.device_count, c_idx);
            drawPillBtn(ctx, pr, .caption, codec.label(), app.bt.active_codec == codec, th.surface);
        }
    }
}
