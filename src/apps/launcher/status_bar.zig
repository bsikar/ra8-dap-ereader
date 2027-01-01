//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Persistent global E-Ink top status-bar mic privacy indicator (`[ * MIC LIVE ]`
//! vs `[ X MIC MUTED ]`) and hardware mic-mute / Push-To-Talk chord detector
//! (`VOL_UP + VOL_DOWN` chord + `CAM_SHUTTER` tap / hold-for-PTT).

const std = @import("std");
const ui_gfx = @import("ui_gfx");

const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;

pub const MicBannerState = struct {
    mic_active: bool = false,
    mic_muted: bool = false,
    usb_call_active: bool = false,
    ptt_held: bool = false,

    pub fn isVisible(self: MicBannerState) bool {
        return self.mic_active or self.usb_call_active;
    }

    pub fn label(self: MicBannerState) []const u8 {
        if (self.mic_muted) return "[ X MIC MUTED ]";
        if (self.ptt_held) return "[ * PTT LIVE ]";
        return "[ * MIC LIVE ]";
    }
};

pub const MicChordAction = enum(u8) {
    none,
    toggle_mute,
    ptt_press,
    ptt_release,
};

/// Zero-heap hardware mic-mute chord & PTT state machine:
/// - `VOL_UP + VOL_DOWN` held simultaneously during an active mic/call session -> `.toggle_mute`
/// - `CAM_SHUTTER` tap (< 300 ms) during active call -> `.toggle_mute`
/// - `CAM_SHUTTER` hold (>= 300 ms) during active call -> `.ptt_press` (unmute while held), `.ptt_release` (re-mute on release)
pub const HardwareMicChordDetector = struct {
    pub const ptt_hold_ms: u32 = 300;

    vol_chord_latched: bool = false,
    shutter_down: bool = false,
    shutter_held_ms: u32 = 0,
    ptt_active: bool = false,

    pub fn update(
        self: *HardwareMicChordDetector,
        mic_session_active: bool,
        vol_up: bool,
        vol_down: bool,
        cam_shutter: bool,
        dt_ms: u32,
    ) MicChordAction {
        if (!mic_session_active) {
            self.vol_chord_latched = false;
            self.shutter_down = false;
            self.shutter_held_ms = 0;
            if (self.ptt_active) {
                self.ptt_active = false;
                return .ptt_release;
            }
            return .none;
        }

        // 1. Hardware VOL_UP + VOL_DOWN simultaneous chord toggles mute immediately.
        if (vol_up and vol_down) {
            if (!self.vol_chord_latched) {
                self.vol_chord_latched = true;
                return .toggle_mute;
            }
        } else {
            self.vol_chord_latched = false;
        }

        // 2. CAM_SHUTTER tap (toggle mute) vs hold-for-PTT.
        if (cam_shutter) {
            if (!self.shutter_down) {
                self.shutter_down = true;
                self.shutter_held_ms = 0;
            } else {
                self.shutter_held_ms +|= dt_ms;
                if (!self.ptt_active and self.shutter_held_ms >= ptt_hold_ms) {
                    self.ptt_active = true;
                    return .ptt_press;
                }
            }
        } else if (self.shutter_down) {
            self.shutter_down = false;
            const was_ptt = self.ptt_active;
            self.ptt_active = false;
            self.shutter_held_ms = 0;
            return if (was_ptt) .ptt_release else .toggle_mute;
        }
        return .none;
    }
};

/// Computes the top-bar rect for the persistent global E-Ink mic status banner.
pub fn bannerRect(vw: u16, vh: u16) Rect {
    if (vw < 160 or vh < 40) return .{};
    const bw: u16 = @min(@as(u16, 224), vw -| 16);
    const bh: u16 = 28;
    const bx: u16 = (vw -| bw) / 2;
    return Rect.init(bx, 4, bw, bh);
}

/// Renders the high-contrast global E-Ink top-bar mic privacy banner (`[ * MIC LIVE ]`
/// vs `[ X MIC MUTED ]`) designed for fast partial `DU` refresh (`< 120 ms`) across
/// every active app whenever USB mic or local recorder is active.
/// Returns `true` when drawn so the caller can schedule a fast `DU` partial refresh.
pub fn drawGlobalMicBanner(state: MicBannerState, ctx: RenderCtx) bool {
    if (!state.isVisible()) return false;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    const r = bannerRect(w, h);
    if (r.isEmpty()) return false;

    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    if (state.mic_muted) {
        // High-contrast outlined pill for MUTED state.
        ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.accent);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), r.insetXY(8, 0), state.label(), .center, th.ink, th.bg);
    } else {
        // Solid inverted black-on-white / accent pill for LIVE hot-mic warning!
        ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.accent);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), r.insetXY(8, 0), state.label(), .center, th.accent_fg, th.accent);
    }
    return true;
}

pub const GlobalStatusBarState = struct {
    pub const bar_height_px: u16 = 40;

    app_title: []const u8 = "Home",
    /// Formatted wall-clock string from real RTC (e.g. `"14:32"` or `"2:32 PM"`), or `"--:--"` when unset.
    clock_text: []const u8 = "--:--",
    battery_pct: u8 = 0,
    battery_known: bool = false,
    battery_charging: bool = false,
    wifi_connected: bool = false,
    wifi_bars: u8 = 0,
    bt_enabled: bool = false,
    bt_connected: bool = false,
    airplane_mode: bool = false,
    frontlight_on: bool = false,
    audio_playing: bool = false,
    rotation_locked: bool = false,
    hold_locked: bool = false,
    mic_active: bool = false,
    mic_muted: bool = false,
};

/// Renders the persistent 40px OS top status bar using crisp `ui_gfx` anti-aliased
/// Liberation 2 typography and vector icons (replacing tiny 5x7 ASCII glyphs).
pub noinline fn drawGlobalStatusBar(state: GlobalStatusBarState, ctx: RenderCtx) void {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 120 or h < GlobalStatusBarState.bar_height_px) return;

    const th = ctx.theme;
    const bar_h = GlobalStatusBarState.bar_height_px;
    const bar = Rect.init(0, 0, w, bar_h);
    ctx.surf.fillRect(bar, th.bg);
    ctx.surf.hline(0, bar_h - 1, w, th.border_strong);

    const pad_x: u16 = if (w < 540) 12 else 20;
    const icon_sz: u16 = 20;
    const icon_y: u16 = (bar_h -| icon_sz) / 2;
    const gap: u16 = if (w < 540) 6 else 10;

    // 1. Right-aligned hardware status indicators (battery, radios/airplane, FL, audio, locks).
    var rx: u16 = w -| pad_x;
    const bat_icon_w: u16 = 24;
    if (rx >= bat_icon_w + 44) {
        rx -|= bat_icon_w;
        ui_gfx.drawBatteryIcon(
            ctx.surf,
            rx,
            (bar_h -| bat_icon_w) / 2,
            bat_icon_w,
            if (state.battery_known) state.battery_pct else 0,
            state.battery_charging,
            th.ink,
            th.bg,
        );
        var bbuf: [12]u8 = undefined;
        const btxt = if (state.battery_known) ui_gfx.fmt.fmtPercent(&bbuf, @min(state.battery_pct, 100)) else "--%";
        const pct_w: u16 = 44;
        rx -|= (pct_w +| 4);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(rx, 0, pct_w, bar_h -| 1), btxt, .right, th.ink, th.bg);
    }

    if (state.airplane_mode) {
        if (rx > pad_x + 120 + icon_sz + gap) {
            rx -|= (icon_sz +| gap);
            ui_gfx.drawIcon(ctx.surf, .airplane, rx, icon_y, icon_sz, th.ink, th.bg);
        }
        if (state.bt_enabled and rx > pad_x + 120 + icon_sz + gap) {
            rx -|= (icon_sz +| gap);
            ui_gfx.drawIcon(ctx.surf, .bluetooth, rx, icon_y, icon_sz, if (state.bt_connected) th.ink else th.muted, th.bg);
        }
    } else {
        if (state.wifi_connected and rx > pad_x + 120 + icon_sz + gap) {
            rx -|= (icon_sz +| gap);
            ui_gfx.drawWifiIcon(ctx.surf, rx, icon_y, icon_sz, @max(state.wifi_bars, 1), th.ink, th.bg);
        }
        if (state.bt_enabled and rx > pad_x + 120 + icon_sz + gap) {
            rx -|= (icon_sz +| gap);
            ui_gfx.drawIcon(ctx.surf, .bluetooth, rx, icon_y, icon_sz, if (state.bt_connected) th.ink else th.muted, th.bg);
        }
    }
    if (state.frontlight_on and rx > pad_x + 120 + icon_sz + gap) {
        rx -|= (icon_sz +| gap);
        ui_gfx.drawIcon(ctx.surf, .sun, rx, icon_y, icon_sz, th.ink, th.bg);
    }
    if (state.audio_playing and rx > pad_x + 120 + icon_sz + gap) {
        rx -|= (icon_sz +| gap);
        ui_gfx.drawIcon(ctx.surf, .music, rx, icon_y, icon_sz, th.ink, th.bg);
    }
    if (state.rotation_locked and rx > pad_x + 120 + icon_sz + gap) {
        rx -|= (icon_sz +| gap);
        ui_gfx.drawIcon(ctx.surf, .rotate, rx, icon_y, icon_sz, th.muted, th.bg);
    }
    if (state.hold_locked and rx > pad_x + 120 + icon_sz + gap) {
        rx -|= (icon_sz +| gap);
        ui_gfx.drawIcon(ctx.surf, .lock, rx, icon_y, icon_sz, th.ink, th.bg);
    }

    // 2. Center: wall-clock time (or hot-mic privacy pill when active).
    if (state.mic_active) {
        _ = drawGlobalMicBanner(.{ .mic_active = true, .mic_muted = state.mic_muted }, ctx);
    } else if (state.clock_text.len > 0 and w >= 240) {
        const clk_w: u16 = if (w < 540) 88 else 128;
        const clk_x: u16 = (w -| clk_w) / 2;
        if (clk_x + clk_w <= rx -| 6) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(clk_x, 0, clk_w, bar_h -| 1), state.clock_text, .center, th.ink, th.bg);
        }
    }

    // 3. Left: active app title.
    const title_max_x: u16 = if (w >= 240) @min((w -| 128) / 2 -| 8, rx -| 8) else rx -| 8;
    if (state.app_title.len > 0 and title_max_x > pad_x + 16) {
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.caption),
            Rect.init(pad_x, 0, title_max_x -| pad_x, bar_h -| 1),
            state.app_title,
            .left,
            th.ink,
            th.bg,
        );
    }
}

pub const SwitcherItem = struct {
    id: []const u8,
    title: []const u8,
    active: bool = false,
};

pub const SwitcherLayout = struct {
    modal: Rect = .{},
    close_btn: Rect = .{},
    home_btn: Rect = .{},
    item_rects: [8]Rect = @splat(.{}),
    item_count: usize = 0,
};

/// Single-source geometry for the interactive App Switcher modal (`RA8FW-2529`).
pub fn computeSwitcherLayout(vw: u16, vh: u16, count: usize) SwitcherLayout {
    var lo = SwitcherLayout{};
    if (vw < 200 or vh < 200) return lo;
    const modal_w: u16 = @min(vw -| 48, 640);
    const n: usize = @min(count, 8);
    const row_h: u16 = 60;
    const row_gap: u16 = 10;
    const modal_h: u16 = @min(vh -| 80, @as(u16, 176) +| @as(u16, @intCast(n)) *| (row_h +| row_gap));
    lo.modal = Rect.init((vw -| modal_w) / 2, (vh -| modal_h) / 2, modal_w, modal_h);
    const content = ui_gfx.chrome.modalContentRect(lo.modal, true);
    if (content.isEmpty()) return lo;

    const btn_h: u16 = 48;
    const bot_y: u16 = lo.modal.bottom() -| (btn_h +| 16);
    const btn_w: u16 = @min(180, (content.w -| 12) / 2);
    lo.home_btn = Rect.init(content.x, bot_y, btn_w, btn_h);
    lo.close_btn = Rect.init(content.right() -| btn_w, bot_y, btn_w, btn_h);

    var cy: u16 = content.y;
    for (0..n) |i| {
        if (cy + row_h > bot_y -| 12) break;
        lo.item_rects[i] = Rect.init(content.x, cy, content.w, row_h);
        lo.item_count += 1;
        cy +|= row_h +| row_gap;
    }
    return lo;
}

/// Renders the interactive App Switcher overlay modal so long-pressing the status bar
/// never creates an invisible input trap (`RA8FW-2529`).
pub noinline fn drawAppSwitcherOverlay(items: []const SwitcherItem, selected_idx: usize, ctx: RenderCtx) SwitcherLayout {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    const lo = computeSwitcherLayout(w, h, items.len);
    if (lo.modal.isEmpty()) return lo;
    const th = ctx.theme;
    ui_gfx.chrome.drawModalFrame(ctx, lo.modal, "App Switcher", "Tap an app to switch, or press Back to close");

    for (0..lo.item_count) |i| {
        const r = lo.item_rects[i];
        const sel = i == selected_idx;
        const fill = if (sel) th.accent else th.surface;
        const fg = if (sel) th.accent_fg else th.ink;
        const rad = @min(th.radius_card, r.h / 3);
        ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill);
        if (!sel) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, th.border_strong);
        const inner = r.insetXY(16, 4);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), inner, items[i].title, .left, fg, fill);
        if (items[i].active) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), inner, "ACTIVE", .right, fg, fill);
        }
    }

    const rad_b = @min(th.radius_pill, lo.home_btn.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, lo.home_btn, rad_b, th.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, lo.home_btn, rad_b, 2, th.border_strong);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.home_btn, "Home", .center, th.ink, th.surface);

    ui_gfx.fillRoundedRect(ctx.surf, lo.close_btn, rad_b, th.accent);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.close_btn, "Close", .center, th.accent_fg, th.accent);
    return lo;
}

test "RA8FW-2644 & RA8FW-2529: GlobalStatusBar and AppSwitcherOverlay render cleanly with 0 OOB" {
    const buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(1072, .gray4) * 640);
    defer std.testing.allocator.free(buf);
    var surf = ui_gfx.Surface.init(1072, 640, buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };
    surf.clear(ui_gfx.Theme.epaper_light.bg);

    drawGlobalStatusBar(.{
        .app_title = "Settings",
        .clock_text = "14:32",
        .battery_pct = 82,
        .battery_known = true,
        .wifi_connected = true,
        .wifi_bars = 3,
        .bt_enabled = true,
        .frontlight_on = true,
        .audio_playing = true,
    }, ctx);
    const crc_wifi = surf.crc32();

    drawGlobalStatusBar(.{
        .app_title = "Settings",
        .clock_text = "--:--",
        .airplane_mode = true,
        .battery_known = false,
    }, ctx);
    try std.testing.expect(surf.crc32() != crc_wifi);

    const items = [_]SwitcherItem{
        .{ .id = "reader", .title = "E-Reader", .active = true },
        .{ .id = "dap", .title = "Music" },
        .{ .id = "settings", .title = "Settings" },
    };
    const slo = drawAppSwitcherOverlay(&items, 1, ctx);
    try std.testing.expectEqual(@as(usize, 3), slo.item_count);
    try std.testing.expect(slo.item_rects[0].h >= ui_gfx.chrome.min_touch_standard_px);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}

test "HardwareMicChordDetector detects VOL_UP+VOL_DOWN mute chord and CAM_SHUTTER tap/PTT" {
    var det = HardwareMicChordDetector{};
    // Ignored when no mic/call session is active.
    try std.testing.expectEqual(MicChordAction.none, det.update(false, true, true, false, 10));

    // VOL_UP + VOL_DOWN fires once per chord press, never repeating until released.
    try std.testing.expectEqual(MicChordAction.toggle_mute, det.update(true, true, true, false, 10));
    try std.testing.expectEqual(MicChordAction.none, det.update(true, true, true, false, 50));
    try std.testing.expectEqual(MicChordAction.none, det.update(true, false, true, false, 10));
    try std.testing.expectEqual(MicChordAction.toggle_mute, det.update(true, true, true, false, 10));
    _ = det.update(true, false, false, false, 10);

    // CAM_SHUTTER short tap (< 300ms) -> toggle_mute on release.
    try std.testing.expectEqual(MicChordAction.none, det.update(true, false, false, true, 50));
    try std.testing.expectEqual(MicChordAction.toggle_mute, det.update(true, false, false, false, 50));

    // CAM_SHUTTER hold (>= 300ms) -> ptt_press, then ptt_release on release.
    try std.testing.expectEqual(MicChordAction.none, det.update(true, false, false, true, 100));
    try std.testing.expectEqual(MicChordAction.ptt_press, det.update(true, false, false, true, 320));
    try std.testing.expectEqual(MicChordAction.ptt_release, det.update(true, false, false, false, 20));
}

test "drawGlobalMicBanner renders distinct high-contrast MIC LIVE vs MIC MUTED pixels with zero OOB" {
    const buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(1072, .gray4) * 64);
    defer std.testing.allocator.free(buf);
    var surf = ui_gfx.Surface.init(1072, 64, buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    surf.clear(ui_gfx.Theme.epaper_light.bg);
    try std.testing.expect(!drawGlobalMicBanner(.{ .mic_active = false }, ctx));

    try std.testing.expect(drawGlobalMicBanner(.{ .mic_active = true, .mic_muted = false }, ctx));
    const crc_live = surf.crc32();

    surf.clear(ui_gfx.Theme.epaper_light.bg);
    try std.testing.expect(drawGlobalMicBanner(.{ .mic_active = true, .mic_muted = true }, ctx));
    const crc_muted = surf.crc32();

    try std.testing.expect(crc_live != crc_muted);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}
