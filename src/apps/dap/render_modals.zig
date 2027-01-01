//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! DAP overlays, drawers, and fault banners:
//! - Plain-English Now Playing fault banner (`RA8FW-2540`, `RA8FW-2317`, `RA8FW-2333`, `RA8FW-2342`)
//! - Up-Next Queue drawer (`RA8FW-2592`)
//! - Now Playing Overflow drawer: Sleep Timer (`end_of_track` + presets), A-B Loop, Gapless, Track Info (`RA8FW-2372`, `RA8FW-2592`)
//! - Labeled 8-Filter DAC picker modal (`RA8FW-2595`, `RA8FW-2649`)
//! - Dual-Jack conflict prompt modal (`RA8FW-2333`)
//! - PEQ Freq/Q/Type/Reset/Save/AutoEQ editor strip (`RA8FW-2558`, `RA8FW-2593`, `RA8FW-2649`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_layout = @import("layout.zig");
const dap_render = @import("render.zig");

const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;
const txt = dap_render.txt;
const pill = dap_render.pill;

/// Plain-English fault banner shown prominently on Now Playing whenever audio is blocked
/// (`wet_jack_muted`, `recoverable_desktop_oc`, `hard_dc_offset`, `aux_pg_short`,
/// `thermal_critical`, `track_load_error`, or `otg_overcurrent`).
pub noinline fn drawNowPlayingFaultBanner(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const msg = app.activeFaultBannerText() orelse return;
    const th = ctx.theme;
    const w = lo.viewport.w;
    const bar = Rect.init(20, lo.header.bottom() +| 4, w -| 40, 44);
    ui_gfx.drawCardElevated(ctx.surf, bar, th.radius_pill, th.accent, th.border_strong, 2);
    const has_rearm = app.out_ctrl.fault_class == .recoverable_desktop_oc;
    const tw = if (has_rearm and bar.w > 220) bar.w -| 168 else bar.w -| 24;
    txt(ctx, Rect.init(bar.x +| 12, bar.y, tw, bar.h), .caption, msg, .left, th.accent_fg, th.accent);
    if (has_rearm and bar.w > 220) {
        pill(ctx, Rect.init(bar.right() -| 144, bar.y +| 6, 134, 32), .caption, "Re-arm Amp", false, th.accent_fg, th.bg);
    }
}

pub fn faultRearmButtonRect(lo: *const dap_layout.Layout) Rect {
    const bar = Rect.init(20, lo.header.bottom() +| 4, lo.viewport.w -| 40, 44);
    if (bar.w <= 220) return .{};
    return Rect.init(bar.right() -| 144, bar.y +| 6, 134, 32);
}

pub const QueueDrawerRects = struct {
    sheet: Rect = .{},
    close_btn: Rect = .{},
    clear_btn: Rect = .{},
    rows: [8]Rect = @splat(.{}),
    row_remove: [8]Rect = @splat(.{}),
};

pub fn computeQueueDrawerRects(lo: *const dap_layout.Layout) QueueDrawerRects {
    var r: QueueDrawerRects = .{};
    const w = lo.viewport.w;
    const h = lo.viewport.h;
    const sw = @min(w -| 48, 760);
    const sh = @min(h -| 160, 720);
    r.sheet = Rect.init((w -| sw) / 2, (h -| sh) / 2, sw, sh);
    r.close_btn = Rect.init(r.sheet.right() -| 116, r.sheet.y +| 14, 100, 36);
    r.clear_btn = Rect.init(r.sheet.right() -| 228, r.sheet.y +| 14, 100, 36);
    var y = r.sheet.y +| 68;
    const row_h: u16 = 62;
    for (0..8) |i| {
        if (y +| row_h > r.sheet.bottom() -| 16) break;
        r.rows[i] = Rect.init(r.sheet.x +| 18, y, r.sheet.w -| 36, row_h -| 6);
        r.row_remove[i] = Rect.init(r.rows[i].right() -| 86, r.rows[i].y +| 10, 76, 36);
        y +|= row_h;
    }
    return r;
}

pub noinline fn drawQueueDrawer(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const r = computeQueueDrawerRects(lo);
    ui_gfx.fillRectScrim(ctx.surf, Rect.init(0, 0, lo.viewport.w, lo.viewport.h));
    ui_gfx.drawCardElevated(ctx.surf, r.sheet, th.radius_card, th.bg, th.border_strong, 2);

    var hbuf: [40]u8 = undefined;
    var hw = ui_gfx.fmt.SliceWriter.init(&hbuf);
    hw.writeSlice("UP NEXT QUEUE (");
    hw.writeUint(app.queue_len);
    hw.writeByte(')');
    txt(ctx, Rect.init(r.sheet.x +| 20, r.sheet.y +| 14, r.sheet.w -| 260, 36), .heading, hw.written(), .left, th.ink, th.bg);
    pill(ctx, r.clear_btn, .caption, "Clear", false, th.border_strong, th.surface);
    pill(ctx, r.close_btn, .caption, "Close", true, th.accent, th.accent_fg);

    if (app.queue_len == 0) {
        txt(ctx, r.sheet.insetXY(24, 96), .body, "Queue is empty", .center, th.muted, th.bg);
        return;
    }
    const base = app.queue_scroll_offset;
    for (0..8) |slot| {
        const qi = base + slot;
        if (qi >= app.queue_len or r.rows[slot].isEmpty()) break;
        const rr = r.rows[slot];
        const active = (qi == app.queue_index);
        const bg = if (active) th.surface else th.bg;
        ui_gfx.drawCardElevated(ctx.surf, rr, th.radius_card, bg, if (active) th.accent else th.border, 1);
        const tid = app.queue[qi];
        const t_title = if (app.lib.findTrack(tid)) |tr| tr.title() else "Unknown Track";
        const t_art = if (app.lib.findTrack(tid)) |tr| tr.artist() else "";
        txt(ctx, Rect.init(rr.x +| 14, rr.y +| 6, rr.w -| 110, 24), .body, t_title, .left, th.ink, bg);
        txt(ctx, Rect.init(rr.x +| 14, rr.y +| 30, rr.w -| 110, 20), .caption, t_art, .left, th.muted, bg);
        pill(ctx, r.row_remove[slot], .caption, "Remove", false, th.border_strong, th.bg);
    }
}

pub const OverflowDrawerRects = struct {
    sheet: Rect = .{},
    sleep_btn: Rect = .{},
    ab_loop_btn: Rect = .{},
    gapless_btn: Rect = .{},
    fav_btn: Rect = .{},
    info_btn: Rect = .{},
    close_btn: Rect = .{},
};

pub fn computeOverflowDrawerRects(lo: *const dap_layout.Layout) OverflowDrawerRects {
    var r: OverflowDrawerRects = .{};
    const w = lo.viewport.w;
    const h = lo.viewport.h;
    const sw = @min(w -| 64, 540);
    const sh: u16 = 404;
    r.sheet = Rect.init((w -| sw) / 2, (h -| sh) / 2, sw, sh);
    const bx = r.sheet.x +| 24;
    const bw = r.sheet.w -| 48;
    r.sleep_btn = Rect.init(bx, r.sheet.y +| 64, bw, 48);
    r.ab_loop_btn = Rect.init(bx, r.sheet.y +| 122, bw, 48);
    r.gapless_btn = Rect.init(bx, r.sheet.y +| 180, bw, 48);
    r.fav_btn = Rect.init(bx, r.sheet.y +| 238, bw, 48);
    r.info_btn = Rect.init(bx, r.sheet.y +| 296, bw, 48);
    r.close_btn = Rect.init(r.sheet.right() -| 116, r.sheet.y +| 14, 96, 36);
    return r;
}

pub noinline fn drawOverflowDrawer(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const r = computeOverflowDrawerRects(lo);
    ui_gfx.fillRectScrim(ctx.surf, Rect.init(0, 0, lo.viewport.w, lo.viewport.h));
    ui_gfx.drawCardElevated(ctx.surf, r.sheet, th.radius_card, th.bg, th.border_strong, 2);
    txt(ctx, Rect.init(r.sheet.x +| 24, r.sheet.y +| 14, r.sheet.w -| 150, 36), .heading, "Playback Options", .left, th.ink, th.bg);
    pill(ctx, r.close_btn, .caption, "Close", true, th.accent, th.accent_fg);

    var sbuf: [48]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&sbuf);
    sw.writeSlice("Sleep Timer: ");
    sw.writeSlice(app.sleepTimerLabel());
    pill(ctx, r.sleep_btn, .body, sw.written(), app.sleep_timer_mode != .off, th.accent, if (app.sleep_timer_mode != .off) th.accent_fg else th.surface);

    var abuf: [48]u8 = undefined;
    var aw = ui_gfx.fmt.SliceWriter.init(&abuf);
    aw.writeSlice("A-B Loop: ");
    aw.writeSlice(app.abLoopLabel());
    const ab_on = app.ab_loop.active or app.ab_loop.mark_a_ms != null;
    pill(ctx, r.ab_loop_btn, .body, aw.written(), ab_on, th.accent, if (ab_on) th.accent_fg else th.surface);

    pill(ctx, r.gapless_btn, .body, if (app.gapless_enabled) "Gapless Playback: ON" else "Gapless Playback: OFF", app.gapless_enabled, th.accent, if (app.gapless_enabled) th.accent_fg else th.surface);
    pill(ctx, r.fav_btn, .body, if (app.isCurrentTrackFavorite()) "Remove from Favorites" else "Add to Favorites", app.isCurrentTrackFavorite(), th.border_strong, th.surface);
    pill(ctx, r.info_btn, .body, "Track Details & Specs", false, th.border_strong, th.surface);
}

pub const FilterPickerRects = struct {
    sheet: Rect = .{},
    close_btn: Rect = .{},
    items: [8]Rect = @splat(.{}),
};

pub fn computeFilterPickerRects(lo: *const dap_layout.Layout) FilterPickerRects {
    var r: FilterPickerRects = .{};
    const w = lo.viewport.w;
    const h = lo.viewport.h;
    const sw = @min(w -| 48, 680);
    const sh = @min(h -| 140, 620);
    r.sheet = Rect.init((w -| sw) / 2, (h -| sh) / 2, sw, sh);
    r.close_btn = Rect.init(r.sheet.right() -| 116, r.sheet.y +| 14, 96, 36);
    var y = r.sheet.y +| 64;
    const row_h: u16 = @max(@min((r.sheet.h -| 80) / 8, 66), 44);
    for (0..8) |i| {
        r.items[i] = Rect.init(r.sheet.x +| 18, y, r.sheet.w -| 36, row_h -| 6);
        y +|= row_h;
    }
    return r;
}

pub noinline fn drawFilterPickerModal(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const r = computeFilterPickerRects(lo);
    ui_gfx.fillRectScrim(ctx.surf, Rect.init(0, 0, lo.viewport.w, lo.viewport.h));
    ui_gfx.drawCardElevated(ctx.surf, r.sheet, th.radius_card, th.bg, th.border_strong, 2);
    txt(ctx, Rect.init(r.sheet.x +| 20, r.sheet.y +| 14, r.sheet.w -| 150, 36), .heading, "DAC Digital Filter", .left, th.ink, th.bg);
    pill(ctx, r.close_btn, .caption, "Close", true, th.accent, th.accent_fg);

    for (0..8) |i| {
        const preset: dap_dsp.DacFilterPreset = @fromBackingInt(@as(u3, @intCast(i)));
        const rr = r.items[i];
        const active = (app.dsp_state.dac_filter == preset);
        const bg = if (active) th.accent else th.surface;
        const fg = if (active) th.accent_fg else th.ink;
        ui_gfx.drawCardElevated(ctx.surf, rr, th.radius_card, bg, if (active) th.accent else th.border, 1);
        txt(ctx, Rect.init(rr.x +| 14, rr.y +| 4, rr.w -| 28, 22), .body, preset.label(), .left, fg, bg);
        if (rr.h >= 44) {
            txt(ctx, Rect.init(rr.x +| 14, rr.y +| 26, rr.w -| 28, 18), .caption, preset.description(), .left, if (active) th.accent_fg else th.muted, bg);
        }
    }
}

pub const DualJackRects = struct {
    sheet: Rect = .{},
    use_35: Rect = .{},
    use_44: Rect = .{},
    dismiss: Rect = .{},
};

pub fn computeDualJackRects(lo: *const dap_layout.Layout) DualJackRects {
    var r: DualJackRects = .{};
    const w = lo.viewport.w;
    const h = lo.viewport.h;
    const sw = @min(w -| 64, 560);
    const sh: u16 = 250;
    r.sheet = Rect.init((w -| sw) / 2, (h -| sh) / 2, sw, sh);
    r.use_35 = Rect.init(r.sheet.x +| 20, r.sheet.y +| 122, (r.sheet.w -| 52) / 2, 48);
    r.use_44 = Rect.init(r.use_35.right() +| 12, r.sheet.y +| 122, (r.sheet.w -| 52) / 2, 48);
    r.dismiss = Rect.init(r.sheet.x +| 20, r.sheet.y +| 184, r.sheet.w -| 40, 44);
    return r;
}

pub noinline fn drawDualJackPromptModal(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const r = computeDualJackRects(lo);
    ui_gfx.fillRectScrim(ctx.surf, Rect.init(0, 0, lo.viewport.w, lo.viewport.h));
    ui_gfx.drawCardElevated(ctx.surf, r.sheet, th.radius_card, th.bg, th.border_strong, 2);
    txt(ctx, Rect.init(r.sheet.x +| 20, r.sheet.y +| 18, r.sheet.w -| 40, 32), .heading, "Both Headphone Jacks Plugged", .left, th.ink, th.bg);
    const warn_s = if (app.out_ctrl.amp_mode == .desktop)
        "Desktop +/-12V active on 4.4mm. Unplug sensitive 3.5mm IEMs or select active jack:"
    else
        "Choose which headphone output to drive (the other jack is relay-isolated):";
    txt(ctx, Rect.init(r.sheet.x +| 20, r.sheet.y +| 58, r.sheet.w -| 40, 48), .caption, warn_s, .left, th.muted, th.bg);
    pill(ctx, r.use_35, .body, "Use 3.5mm SE", app.out_ctrl.route == .se_3_5mm, th.accent, if (app.out_ctrl.route == .se_3_5mm) th.accent_fg else th.surface);
    pill(ctx, r.use_44, .body, "Use 4.4mm BAL", app.out_ctrl.route == .bal_4_4mm, th.accent, if (app.out_ctrl.route == .bal_4_4mm) th.accent_fg else th.surface);
    pill(ctx, r.dismiss, .caption, "Keep Current", false, th.border_strong, th.bg);
}

test "modal geometry helpers produce non-empty rects on 1072x1344 and 480x760" {
    for ([_][2]u16{ .{ 1072, 1344 }, .{ 480, 760 } }) |sz| {
        const lo = dap_layout.Layout.compute(sz[0], sz[1], false);
        try std.testing.expect(!computeQueueDrawerRects(&lo).sheet.isEmpty());
        try std.testing.expect(!computeOverflowDrawerRects(&lo).sleep_btn.isEmpty());
        try std.testing.expect(!computeFilterPickerRects(&lo).items[7].isEmpty());
        try std.testing.expect(!computeDualJackRects(&lo).use_44.isEmpty());
    }
}
