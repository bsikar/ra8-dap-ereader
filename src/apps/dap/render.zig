//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Display-agnostic concrete DAP renderer backed by `ui_gfx.RenderCtx`,
//! baked 4-bit AA Liberation 2 fonts, semantic `Theme` tokens, and single-source
//! `layout.zig` geometry. Zero `anytype`, zero raw `u4` pixel coupling.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_lib = @import("library.zig");
const dap_out = @import("output.zig");
const dap_layout = @import("layout.zig");
const render_panels = @import("render_panels.zig");
const render_usb_dac = @import("render_usb_dac.zig");
const render_modals = @import("render_modals.zig");
const render_sheets = @import("render_sheets.zig");

const Color = ui_gfx.Color;
const Rect = ui_gfx.Rect;
const Surface = ui_gfx.Surface;
const RenderCtx = ui_gfx.RenderCtx;
const FontRole = ui_gfx.FontRole;
const TextAlign = ui_gfx.TextAlign;

pub const RenderStats = struct {
    screen: dap_app.Screen,
    primitives: u32 = 0,
};

pub noinline fn draw(app: *const dap_app.DapApp, ctx: RenderCtx) RenderStats {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    ctx.surf.clear(ctx.theme.bg);
    if (w < 16 or h < 16) return .{ .screen = app.screen, .primitives = 1 };
    const lo = dap_layout.Layout.compute(w, h, app.out_ctrl.active_lockout != .none);
    drawTopHeader(app, ctx, &lo);
    switch (app.screen) {
        .library => drawLibrary(app, ctx, &lo),
        .now_playing => drawNowPlaying(app, ctx, &lo),
        .eq_editor => drawEqEditor(app, ctx, &lo),
        .output_amp => render_panels.drawOutputAmp(app, ctx, &lo),
        .recorder => render_panels.drawRecorder(app, ctx, &lo),
        .usb_dac => render_usb_dac.drawUsbDacScreen(app, ctx, &lo),
    }
    if (app.screen == .now_playing) {
        const th = ctx.theme;
        render_modals.drawNowPlayingFaultBanner(app, ctx, &lo);
        if (!lo.np_seek_back_15.isEmpty()) pill(ctx, lo.np_seek_back_15, .caption, "-15s", false, th.border_strong, th.bg);
        if (!lo.np_seek_fwd_15.isEmpty()) pill(ctx, lo.np_seek_fwd_15, .caption, "+15s", false, th.border_strong, th.bg);
        if (!lo.np_overflow_pill.isEmpty()) {
            const ov_lbl = if (app.sleep_timer_mode != .off) "Options (ZZZ)" else "Options...";
            pill(ctx, lo.np_overflow_pill, .caption, ov_lbl, app.sleep_timer_mode != .off, th.accent, if (app.sleep_timer_mode != .off) th.accent_fg else th.surface);
        }
    }
    switch (app.active_drawer) {
        .none => {},
        .queue => render_modals.drawQueueDrawer(app, ctx, &lo),
        .overflow => render_modals.drawOverflowDrawer(app, ctx, &lo),
        .filter_picker => render_modals.drawFilterPickerModal(app, ctx, &lo),
        .dual_jack => render_modals.drawDualJackPromptModal(app, ctx, &lo),
    }
    drawBottomNav(app, ctx, &lo);
    if (app.track_modal != .none) render_panels.drawTrackModal(app, ctx, &lo);
    if (app.sheets.active != .none) render_sheets.drawOverlaySheet(app, ctx, &lo);
    if (app.safety_modal != .none) render_panels.drawSafetyConfirmModal(app, ctx, &lo);
    if (app.track_load_error != null) render_panels.drawTrackErrorBanner(app, ctx, &lo);
    return .{ .screen = app.screen, .primitives = 1 };
}

pub noinline fn txt(ctx: RenderCtx, r: Rect, role: FontRole, s: []const u8, align_h: TextAlign, fg: Color, bg: Color) void {
    if (r.isEmpty() or s.len == 0) return;
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(role), r, s, align_h, fg, bg);
}

pub noinline fn pill(ctx: RenderCtx, r: Rect, role: FontRole, s: []const u8, filled: bool, fg: Color, bg: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const rad = @min(ctx.theme.radius_pill, r.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, if (filled) fg else bg);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, fg);
    const pad: u16 = @min(10, r.w / 6);
    txt(ctx, r.insetXY(pad, 0), role, s, .center, if (filled) bg else fg, if (filled) fg else bg);
}

pub noinline fn fillAreaTone(ctx: RenderCtx, r: Rect, alpha_accent: u8) void {
    if (r.isEmpty()) return;
    const blended = Color.blend(ctx.theme.accent, ctx.theme.bg, alpha_accent);
    ui_gfx.fillRectDither(ctx.surf, r, blended.toGray8());
}

fn drawBackPillCompat(ctx: RenderCtx, rect: Rect, label: []const u8) void {
    if (@hasDecl(ui_gfx.chrome, "drawBackPill")) {
        ui_gfx.chrome.drawBackPill(ctx, rect, label);
        return;
    }
    const br = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (br.w < 24 or br.h < 20) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, br.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, br, rad, th.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, br, rad, 2, th.border_strong);
    const icon_sz: u16 = @min(@max(br.h -| 20, 14), 22);
    const iy: u16 = br.y +| (br.h -| icon_sz) / 2;
    if (br.w >= 76 and label.len > 0) {
        const ix: u16 = br.x +| 12;
        ui_gfx.drawIcon(ctx.surf, .back, ix, iy, icon_sz, th.ink, th.bg);
        const lbl_x = ix +| icon_sz +| 4;
        const lbl_r = Rect.init(lbl_x, br.y, br.right() -| (lbl_x +| 8), br.h);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lbl_r, label, .center, th.ink, th.bg);
    } else {
        const ix: u16 = br.x +| (br.w -| icon_sz) / 2;
        ui_gfx.drawIcon(ctx.surf, .back, ix, iy, icon_sz, th.ink, th.bg);
    }
}
/// Draws a crisp geometric microphone capsule + cradle icon for Field Recorder chrome.
fn drawMicIcon(surf: *Surface, x: u16, y: u16, size: u16, fg: Color, bg: Color) void {
    if (size < 12) return;
    const cx: i32 = @as(i32, x) + @as(i32, size / 2);
    const cap_w: u16 = @max(size / 3, 6);
    const cap_h: u16 = @max((size * 5) / 10, 8);
    const cap_x: u16 = @intCast(@max(cx - @as(i32, cap_w / 2), 0));
    const cap_y: u16 = y +| 2;
    ui_gfx.fillRoundedRect(surf, Rect.init(cap_x, cap_y, cap_w, cap_h), cap_w / 2, fg);
    const arc_r: i32 = @max(@divTrunc(@as(i32, size) * 5, 16), 4);
    const arc_cy: i32 = @as(i32, cap_y +| cap_h) - @divTrunc(arc_r, 3);
    ui_gfx.drawArcAA(surf, cx, arc_cy, arc_r, 2, 90, 180, fg, bg);
    const stem_y: u16 = @intCast(@max(arc_cy + arc_r, 0));
    const base_y: u16 = y +| size -| 3;
    if (base_y > stem_y) {
        surf.fillRect(Rect.init(@intCast(@max(cx - 1, 0)), stem_y, 2, base_y -| stem_y), fg);
    }
    const base_w: u16 = @max(size / 2, 8);
    surf.fillRect(Rect.init(@intCast(@max(cx - @as(i32, base_w / 2), 0)), base_y, base_w, 2), fg);
}
/// Draws a crisp concentric record-dot icon for the REC navigation tab.
fn drawRecDotIcon(surf: *Surface, x: u16, y: u16, size: u16, fg: Color, bg: Color) void {
    if (size < 12) return;
    const cx: i32 = @as(i32, x) + @as(i32, size / 2);
    const cy: i32 = @as(i32, y) + @as(i32, size / 2);
    const outer_r: i32 = @max(@as(i32, size / 2) - 2, 5);
    const inner_r: i32 = @max(@divTrunc(outer_r * 5, 10), 3);
    ui_gfx.strokeCircleAA(surf, cx, cy, outer_r, 2, fg, bg);
    ui_gfx.fillCircleAA(surf, cx, cy, inner_r, fg, bg);
}

fn writeTwoDigits(w: *ui_gfx.fmt.SliceWriter, v: u64) void {
    const clamped = v % 100;
    w.writeByte(@intCast('0' + (clamped / 10)));
    w.writeByte(@intCast('0' + (clamped % 10)));
}

pub noinline fn formatMmSs(ms: u32, buf: []u8) []const u8 {
    var w = ui_gfx.fmt.SliceWriter.init(buf);
    const total_s: u64 = ms / 1000;
    if (total_s >= 3600) {
        w.writeUint(total_s / 3600);
        w.writeByte(':');
        writeTwoDigits(&w, (total_s % 3600) / 60);
        w.writeByte(':');
        writeTwoDigits(&w, total_s % 60);
    } else {
        w.writeUint(total_s / 60);
        w.writeByte(':');
        writeTwoDigits(&w, total_s % 60);
    }
    return w.written();
}

pub noinline fn formatElapsed(pos_ms: u32, dur_ms: u32, buf: []u8) []const u8 {
    if (dur_ms > 0 and dur_ms < 1000) {
        var w = ui_gfx.fmt.SliceWriter.init(buf);
        const tenths: u64 = @min((@as(u64, pos_ms) + 50) / 100, 9);
        w.writeSlice("0:00.");
        w.writeByte(@intCast('0' + tenths));
        return w.written();
    }
    return formatMmSs(pos_ms, buf);
}

pub fn formatDurationOrDash(ms: u32, buf: []u8) []const u8 {
    if (ms == 0) return "--:--";
    if (ms < 1000) {
        var w = ui_gfx.fmt.SliceWriter.init(buf);
        const tenths: u64 = @max(@min((@as(u64, ms) + 50) / 100, 9), 1);
        w.writeSlice("0:00.");
        w.writeByte(@intCast('0' + tenths));
        return w.written();
    }
    return formatMmSs(ms, buf);
}

pub fn formatHiResBadge(tr: *const dap_lib.TrackMeta, out: []u8) []const u8 {
    return tr.formatBadgeWithSep(" \xC2\xB7 ", out);
}

fn formatBitrateBadge(app: *const dap_app.DapApp, tr: *const dap_lib.TrackMeta, out: []u8) []const u8 {
    const ch: u8 = if (app.loaded_track) |lt| lt.channels else 2;
    var kbps = tr.estimatedBitrateKbps(ch);
    if (kbps == 0) {
        if (app.loaded_track) |lt| {
            if (lt.bitrate_kbps > 0) {
                kbps = lt.bitrate_kbps;
            } else if (lt.total_bytes > 0 and app.duration_ms > 0) {
                kbps = @intCast(@min((@as(u64, lt.total_bytes) * 8) / app.duration_ms, std.math.maxInt(u32)));
            }
        }
    }
    var w = ui_gfx.fmt.SliceWriter.init(out);
    if (kbps >= 10_000) {
        const tenths_mbps = (kbps + 50) / 100;
        w.writeDeciUnsigned(tenths_mbps);
        w.writeSlice(" Mbps");
    } else if (kbps > 0) {
        w.writeUint(kbps);
        w.writeSlice(" kbps");
    } else {
        w.writeSlice(if (tr.codec.isLossless()) "Lossless" else "Audio");
    }
    return w.written();
}

fn isUnknownMeta(s: []const u8) bool {
    return s.len == 0 or std.mem.eql(u8, s, "--");
}

pub noinline fn formatTrackSubtitle(tr: *const dap_lib.TrackMeta, buf: []u8) []const u8 {
    const art = tr.artist();
    const alb = tr.album();
    const has_art = !isUnknownMeta(art);
    const has_alb = !isUnknownMeta(alb);
    if (has_art and has_alb) return fmtJoin(buf, art, " \xC2\xB7 ", alb);
    if (has_art) return art;
    if (has_alb) return alb;
    return "Unknown Artist";
}

noinline fn fmtJoin(buf: []u8, a: []const u8, sep: []const u8, b: []const u8) []const u8 {
    var w = ui_gfx.fmt.SliceWriter.init(buf);
    w.writeSlice(a);
    w.writeSlice(sep);
    w.writeSlice(b);
    return w.written();
}

noinline fn fmtCount(buf: []u8, n: u64, unit: []const u8) []const u8 {
    var w = ui_gfx.fmt.SliceWriter.init(buf);
    w.writeUint(n);
    w.writeByte(' ');
    w.writeSlice(unit);
    return w.written();
}

fn routeIconKind(route: dap_out.OutputRoute) ui_gfx.IconKind {
    return switch (route) {
        .se_3_5mm => .jack_35,
        .bal_4_4mm => .jack_44,
        .bluetooth => .bluetooth,
        .usb_dac => .sliders,
    };
}

noinline fn drawTopHeader(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    ui_gfx.fillRectDither(ctx.surf, lo.header, th.surface.toGray8());
    ctx.surf.fillRect(Rect.init(lo.header.x, lo.header.bottom() -| 2, lo.header.w, 2), th.border_strong);
    if (!lo.header_back_pill.isEmpty()) {
        drawBackPillCompat(ctx, lo.header_back_pill, if (app.screen == .library) "Home" else "Back");
    }
    const title = switch (app.screen) {
        .library => "MUSIC LIBRARY",
        .now_playing => "NOW PLAYING",
        .eq_editor => if (app.dsp_state.peq_active) "10-BAND PARAMETRIC EQ" else "10-BAND GRAPHIC EQ",
        .output_amp => "OUTPUT & AMP STAGE",
        .recorder => "FIELD RECORDER",
        .usb_dac => "DESKTOP USB-DAC",
    };
    if (!lo.header_icon.isEmpty()) {
        if (app.screen == .recorder) {
            drawMicIcon(ctx.surf, lo.header_icon.x, lo.header_icon.y, lo.header_icon.w, th.ink, th.surface);
        } else {
            const hdr_icon: ui_gfx.IconKind = switch (app.screen) {
                .library => .toc,
                .now_playing => .vinyl,
                .eq_editor => .sliders,
                .output_amp => routeIconKind(app.out_ctrl.route),
                .recorder => .vinyl,
                .usb_dac => .sliders,
            };
            ui_gfx.drawIcon(ctx.surf, hdr_icon, lo.header_icon.x, lo.header_icon.y, lo.header_icon.w, th.ink, th.surface);
        }
    }
    if (!lo.header_title.isEmpty()) {
        const role: FontRole = if (lo.compact) .body else .heading;
        txt(ctx, lo.header_title, role, title, .left, th.ink, th.surface);
    }
    if (app.screen == .library and !lo.lib_search_btn.isEmpty()) {
        const s_lbl = if (app.sheets.search_active) "Clear" else "Search";
        pill(ctx, lo.lib_search_btn, .caption, s_lbl, app.sheets.search_active, th.accent, if (app.sheets.search_active) th.accent_fg else th.bg);
    }
    if (!lo.header_route_pill.isEmpty()) {
        pill(ctx, lo.header_route_pill, .caption, app.out_ctrl.route.label(), false, th.muted, th.bg);
    }
    if (!lo.header_vol_pill.isEmpty()) {
        var vbuf: [16]u8 = undefined;
        const vol_txt = app.dsp_state.volume.formatDb(&vbuf);
        const role: FontRole = if (lo.compact) .caption else .body;
        const muted = app.dsp_state.volume.muted;
        pill(ctx, lo.header_vol_pill, role, vol_txt, !muted, th.accent, if (!muted) th.accent_fg else th.bg);
    }
}

noinline fn drawLibraryRowCardDrilled(ctx: RenderCtx, lo: *const dap_layout.Layout, row_idx: usize, drilled: bool, is_sel: bool, primary: []const u8, secondary: []const u8, badge_txt: ?[]const u8, right_sub: ?[]const u8) bool {
    const card = lo.libraryRowCardFor(row_idx, drilled);
    if (card.isEmpty() or card.w < 32) return false;
    const th = ctx.theme;
    const bg = if (is_sel) th.surface else th.bg;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, bg, if (is_sel) th.border_strong else th.border, if (is_sel) th.card_elevation else 1);
    if (is_sel and card.h > 28) ui_gfx.fillRoundedRect(ctx.surf, Rect.init(card.x +| 2, card.y +| 12, 4, card.h -| 24), 2, th.accent);
    const disc_r: i32 = if (lo.compact) 16 else 21;
    const dcx: i32 = @as(i32, card.x) + disc_r + 16;
    const dcy: i32 = @as(i32, card.y) + @as(i32, card.h / 2);
    const disc_col = Color.fromGray8(20);
    ui_gfx.fillCircleAA(ctx.surf, dcx, dcy, disc_r, disc_col, bg);
    ui_gfx.strokeCircleAA(ctx.surf, dcx, dcy, @max(disc_r - 6, 4), 1, th.muted, disc_col);
    ui_gfx.fillCircleAA(ctx.surf, dcx, dcy, @max(@divTrunc(disc_r, 3), 4), th.surface, disc_col);
    ui_gfx.fillCircleAA(ctx.surf, dcx, dcy, 2, disc_col, th.surface);
    const left_x: u16 = card.x +| @as(u16, @intCast(disc_r * 2)) +| 30;
    const right_w: u16 = if (card.w > 460) 264 else if (card.w > 340) 140 else 0;
    const text_w: u16 = (card.right() -| right_w) -| left_x -| 10;
    txt(ctx, Rect.init(left_x, card.y +| 8, text_w, 30), .body, primary, .left, th.ink, bg);
    txt(ctx, Rect.init(left_x, card.y +| 40, text_w, 22), .caption, secondary, .left, th.muted, bg);
    if (right_w > 0) {
        const rx = card.right() -| right_w -| 12;
        if (right_w >= 200 and badge_txt != null) {
            pill(ctx, Rect.init(rx, card.y +| 10, right_w, 30), .caption, badge_txt.?, is_sel, th.accent, if (is_sel) th.accent_fg else th.bg);
            if (right_sub) |rs| txt(ctx, Rect.init(rx, card.y +| 44, right_w, 22), .caption, rs, .right, th.muted, bg);
        } else if (right_sub) |rs| {
            txt(ctx, Rect.init(rx, card.y +| 18, right_w, 26), .caption, rs, .right, th.muted, bg);
        }
    }
    return true;
}

noinline fn drawTrackListByIds(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout, ids: []const u32) usize {
    const start = @min(app.currentLibOffset(), ids.len);
    const drilled = app.lib_nav.isDrilled();
    var shown: usize = 0;
    for (ids[start..], 0..) |tid, row_idx| {
        const tr = app.lib.findTrack(tid) orelse continue;
        var sub_buf: [112]u8 = undefined;
        const sub_str = formatTrackSubtitle(tr, &sub_buf);
        var bbuf: [40]u8 = undefined;
        var dbuf: [16]u8 = undefined;
        const rsub: ?[]const u8 = if (tr.is_audiobook)
            ui_gfx.fmt.fmtPercent(&dbuf, tr.progressPercent())
        else if (tr.duration_ms > 0)
            formatDurationOrDash(tr.duration_ms, &dbuf)
        else
            null;
        var disc_buf: [140]u8 = undefined;
        const disp_sub = if (tr.disc_no > 1) blk: {
            var dw = ui_gfx.fmt.SliceWriter.init(&disc_buf);
            dw.writeSlice("Disc ");
            dw.writeUint(tr.disc_no);
            dw.writeSlice(" - ");
            dw.writeSlice(sub_str);
            break :blk dw.written();
        } else sub_str;
        if (!drawLibraryRowCardDrilled(ctx, lo, row_idx, drilled, start + row_idx == app.selected_index, tr.title(), disp_sub, formatHiResBadge(tr, &bbuf), rsub)) break;
        shown += 1;
    }
    return shown;
}

noinline fn drawLibrary(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const tabs = [_]dap_lib.BrowseTab{ .artists, .albums, .tracks, .genres, .folders, .cue_sheets, .playlists, .favorites, .audiobooks };
    const tab_labels = [_][]const u8{ "Artists", "Albums", "Tracks", "Genres", "Folders", "CUE", "Lists", "Favs", "Books" };
    for (tabs, tab_labels, 0..) |tab, tlbl, i| {
        const tr = lo.browse_tabs[i].insetXY(4, 5);
        if (tr.w < 12 or tr.h < 12) continue;
        const sel = (tab == app.browse_tab);
        const rad = @min(th.radius_pill, tr.h / 2);
        if (sel) {
            ui_gfx.fillRoundedRect(ctx.surf, tr, rad, th.accent);
            txt(ctx, tr.insetXY(4, 0), .caption, tlbl, .center, th.accent_fg, th.accent);
        } else {
            ui_gfx.fillRoundedRect(ctx.surf, tr, rad, th.surface);
            ui_gfx.strokeRoundedRect(ctx.surf, tr, rad, 1, th.border);
            txt(ctx, tr.insetXY(4, 0), .caption, tlbl, .center, th.muted, th.surface);
        }
    }
    if (lo.browse_rule_y > 0 and lo.viewport.w > 40) {
        ui_gfx.drawRule(ctx.surf, lo.lib_list.x, lo.browse_rule_y, lo.lib_list.w, th.border, false);
    }
    var item_count: usize = 0;
    var tmp_ids: [dap_lib.max_tracks]u32 = undefined;
    var tmp_names: [dap_lib.max_tracks][]const u8 = undefined;
    const off = app.currentLibOffset();
    if (app.sheets.search_active) {
        const n = app.lib.searchTracks(app.sheets.searchQuery(), &tmp_ids);
        item_count = n;
        _ = drawTrackListByIds(app, ctx, lo, tmp_ids[0..n]);
    } else if (app.lib_nav.isDrilled()) {
        render_panels.drawLibraryDrillHeader(app, ctx, lo);
        if (app.lib_nav.drill_level == .artist_albums) {
            const n = app.lib.collectUniqueAlbums(app.lib_nav.drillArtist(), &tmp_names);
            item_count = n;
            const st = @min(off, n);
            for (tmp_names[st..n], 0..) |alb, row_idx| {
                const cnt = app.lib.collectTracksByAlbum(alb, &tmp_ids);
                var sbuf: [32]u8 = undefined;
                if (!drawLibraryRowCardDrilled(ctx, lo, row_idx, true, st + row_idx == app.selected_index, alb, fmtCount(&sbuf, cnt, "track(s)"), "ALBUM >", null)) break;
            }
        } else {
            const n = app.lib_nav.collectDrilledTrackIds(&app.lib, &tmp_ids);
            item_count = n;
            _ = drawTrackListByIds(app, ctx, lo, tmp_ids[0..n]);
        }
    } else switch (app.browse_tab) {
        .artists => {
            const n = app.lib.collectUniqueArtists(&tmp_names);
            item_count = n;
            const st = @min(off, n);
            for (tmp_names[st..n], 0..) |art, row_idx| {
                const cnt = app.lib.collectTracksByArtist(art, &tmp_ids);
                var sbuf: [32]u8 = undefined;
                const display_art = if (isUnknownMeta(art)) "Unknown Artist" else art;
                if (!drawLibraryRowCardDrilled(ctx, lo, row_idx, false, st + row_idx == app.selected_index, display_art, fmtCount(&sbuf, cnt, "track(s)"), "ARTIST >", null)) break;
            }
        },
        .albums => {
            const n = app.lib.collectUniqueAlbums(null, &tmp_names);
            item_count = n;
            const st = @min(off, n);
            for (tmp_names[st..n], 0..) |alb, row_idx| {
                const cnt = app.lib.collectTracksByAlbum(alb, &tmp_ids);
                const first_art = if (cnt > 0) (if (app.lib.findTrack(tmp_ids[0])) |ft| ft.artist() else "") else "";
                var cbuf: [24]u8 = undefined;
                var sbuf: [80]u8 = undefined;
                const cnt_s = fmtCount(&cbuf, cnt, "track(s)");
                const sub = if (isUnknownMeta(first_art)) cnt_s else fmtJoin(&sbuf, first_art, " \xC2\xB7 ", cnt_s);
                const badge = if (app.lib.albumHasMultipleDiscs(alb)) "MULTI-DISC >" else "ALBUM >";
                if (!drawLibraryRowCardDrilled(ctx, lo, row_idx, false, st + row_idx == app.selected_index, alb, sub, badge, null)) break;
            }
        },
        .tracks => {
            const n = app.lib.collectMusicTracks(&tmp_ids);
            item_count = n;
            _ = drawTrackListByIds(app, ctx, lo, tmp_ids[0..n]);
        },
        .genres => {
            const n = app.lib.collectUniqueGenres(&tmp_names);
            item_count = n;
            const st = @min(off, n);
            for (tmp_names[st..n], 0..) |g, row_idx| {
                const cnt = app.lib.collectTracksByGenre(g, &tmp_ids);
                var sbuf: [32]u8 = undefined;
                if (!drawLibraryRowCardDrilled(ctx, lo, row_idx, false, st + row_idx == app.selected_index, g, fmtCount(&sbuf, cnt, "track(s)"), "GENRE >", null)) break;
            }
        },
        .favorites => {
            const n = app.lib.collectFavorites(&tmp_ids);
            item_count = n;
            _ = drawTrackListByIds(app, ctx, lo, tmp_ids[0..n]);
        },
        .folders => {
            const n = app.lib.collectUniqueFolders(&tmp_names);
            item_count = n;
            const st = @min(off, n);
            for (tmp_names[st..n], 0..) |fld, row_idx| {
                const cnt = app.lib.collectTracksByFolder(fld, &tmp_ids);
                var sbuf: [32]u8 = undefined;
                if (!drawLibraryRowCardDrilled(ctx, lo, row_idx, false, st + row_idx == app.selected_index, fld, fmtCount(&sbuf, cnt, "file(s)"), "FOLDER >", null)) break;
            }
        },
        .cue_sheets => {
            item_count = app.lib.cue_count;
            const st = @min(off, item_count);
            for (app.lib.cue_sheets[st..item_count], 0..) |*c, row_idx| {
                var sbuf: [32]u8 = undefined;
                if (!drawLibraryRowCardDrilled(ctx, lo, row_idx, false, st + row_idx == app.selected_index, c.title(), c.path(), "CUE", fmtCount(&sbuf, c.track_count, "track(s)"))) break;
            }
        },
        .playlists => {
            item_count = app.lib.playlist_count;
            const st = @min(off, item_count);
            for (app.lib.playlists[st..item_count], 0..) |*pl, row_idx| {
                var sbuf: [32]u8 = undefined;
                if (!drawLibraryRowCardDrilled(ctx, lo, row_idx, false, st + row_idx == app.selected_index, pl.name(), fmtCount(&sbuf, pl.track_count, "track(s)"), "PLAYLIST", null)) break;
            }
        },
        .audiobooks => {
            const n = app.lib.collectAudiobooks(&tmp_ids);
            item_count = n;
            _ = drawTrackListByIds(app, ctx, lo, tmp_ids[0..n]);
        },
    }
    render_panels.drawLibraryAzRail(ctx, lo, item_count);
    render_panels.drawLibraryPager(app, ctx, lo, item_count);
    if (item_count == 0 and !lo.lib_empty_card.isEmpty()) {
        const ec = lo.lib_empty_card;
        const empty_msg = switch (app.browse_tab) {
            .cue_sheets => "No CUE sheets found",
            .playlists => "No playlists created",
            .audiobooks => "No audiobooks loaded",
            else => "No audio files loaded",
        };
        ui_gfx.drawCardElevated(ctx.surf, ec, th.radius_card, th.surface, th.border, 1);
        const isz: u16 = if (lo.compact) 38 else 48;
        const block_h: u16 = isz +| 12 +| 28 +| (if (ec.h >= 150) @as(u16, 26) else 0);
        const sy: u16 = ec.y +| (ec.h -| block_h) / 2;
        ui_gfx.drawIcon(ctx.surf, .vinyl, ec.x +| (ec.w -| isz) / 2, sy, isz, th.muted, th.surface);
        txt(ctx, Rect.init(ec.x +| 16, sy +| isz +| 12, ec.w -| 32, 28), .body, empty_msg, .center, th.ink, th.surface);
        if (ec.h >= 150) {
            txt(ctx, Rect.init(ec.x +| 16, sy +| isz +| 44, ec.w -| 32, 22), .caption, "Add WAV or FLAC files to /MUSIC on microSD", .center, th.muted, th.surface);
        }
    }
}
/// Applies smooth 4-bit Bayer-dithered anisotropic diagonal groove sheen across the vinyl disc ring.
noinline fn drawVinylSheenDithered(surf: *Surface, cx: i32, cy: i32, inner_r: i32, outer_r: i32) void {
    const r_in2: i32 = inner_r * inner_r;
    const r_out2: i32 = outer_r * outer_r;
    const x0: i32 = @max(cx - outer_r, 0);
    const y0: i32 = @max(cy - outer_r, 0);
    const x1: i32 = @min(cx + outer_r, @as(i32, surf.width()) - 1);
    const y1: i32 = @min(cy + outer_r, @as(i32, surf.height()) - 1);
    if (x0 > x1 or y0 > y1) return;
    var py: i32 = y0;
    while (py <= y1) : (py += 1) {
        const dy = py - cy;
        const dy2 = dy * dy;
        var px: i32 = x0;
        while (px <= x1) : (px += 1) {
            const dx = px - cx;
            const d2 = dx * dx + dy2;
            if (d2 <= r_in2 or d2 >= r_out2) continue;
            // Diagonal axis (-45 / +135 deg): u = dx - dy, cos^2(theta) = u^2 / (2 * d2).
            const u = dx - dy;
            const cos2_q8: u32 = @min((@as(u32, @intCast(u * u)) * 128) / @as(u32, @intCast(@max(d2, 1))), 256);
            if (cos2_q8 < 96) continue;
            const s2: u32 = (cos2_q8 * cos2_q8) >> 8;
            const s4: u32 = (s2 * s2) >> 8;
            const groove_ring: u32 = if ((@as(u32, @intCast(d2)) & 63) < 16) 14 else 0;
            const luma: u8 = @intCast(@min(20 + ((s4 * 116) >> 8) + groove_ring, 152));
            const g4 = ui_gfx.bayerGray4(@intCast(px), @intCast(py), luma);
            surf.setPixel(@intCast(px), @intCast(py), Color.fromGray4(g4));
        }
    }
}

noinline fn drawVinylSleeve(app: *const dap_app.DapApp, ctx: RenderCtx, art: Rect) void {
    if (art.isEmpty()) return;
    const th = ctx.theme;
    const rad = @min(th.radius_card +| 6, art.w / 6);
    ui_gfx.drawCardElevated(ctx.surf, art, rad, th.surface, th.border_strong, @min(th.card_elevation +| 1, 3));
    if (art.w < 120) return;
    const inner = art.inset(if (art.w >= 260) 14 else 8);
    ui_gfx.fillRoundedRectDither(ctx.surf, inner, @max(rad -| 4, 6), th.surface_alt.toGray8());
    ui_gfx.strokeRoundedRect(ctx.surf, inner, @max(rad -| 4, 6), 1, th.border);
    if (render_sheets.blitCoverArtGray4(app, ctx, inner)) return;
    if (art.w >= 260) {
        const t_off: u16 = 26;
        const corners = [_][2]u16{
            .{ art.x +| t_off, art.y +| t_off },
            .{ art.right() -| t_off -| 8, art.y +| t_off },
            .{ art.x +| t_off, art.bottom() -| t_off -| 8 },
            .{ art.right() -| t_off -| 8, art.bottom() -| t_off -| 8 },
        };
        for (corners) |pt| {
            ctx.surf.hline(pt[0], pt[1] +| 3, 8, th.muted);
            ctx.surf.vline(pt[0] +| 3, pt[1], 8, th.muted);
        }
    }
    const cx: i32 = @intCast(art.x + art.w / 2);
    const cy: i32 = @intCast(art.y + art.h / 2);
    const outer_r: i32 = @intCast((art.w -| (if (art.w >= 260) @as(u16, 56) else 28)) / 2);
    if (outer_r < 44) {
        ui_gfx.drawIcon(ctx.surf, .vinyl, art.x +| (art.w -| 64) / 2, art.y +| (art.h -| 64) / 2, 64, th.ink, th.surface_alt);
        return;
    }
    const vinyl_black = Color.fromGray8(18);
    const groove_a = Color.fromGray8(44);
    const groove_b = Color.fromGray8(64);
    ui_gfx.fillCircleAA(ctx.surf, cx, cy, outer_r, vinyl_black, th.surface_alt);
    const lbl_r: i32 = @min(@max(@divTrunc(outer_r, 3) + 10, 32), outer_r - 12);
    drawVinylSheenDithered(ctx.surf, cx, cy, lbl_r + 3, outer_r - 2);
    const step_g: i32 = if (outer_r >= 120) 14 else 12;
    var gr: i32 = outer_r - 10;
    var gi: usize = 0;
    while (gr > lbl_r + 8) : ({
        gr -= step_g;
        gi += 1;
    }) {
        ui_gfx.strokeCircleAA(ctx.surf, cx, cy, gr, 1, if ((gi & 1) == 0) groove_a else groove_b, vinyl_black);
    }
    ui_gfx.fillCircleAA(ctx.surf, cx, cy, lbl_r, th.bg, vinyl_black);
    ui_gfx.strokeCircleAA(ctx.surf, cx, cy, lbl_r, 3, th.accent, vinyl_black);
    if (lbl_r >= 44) ui_gfx.strokeCircleAA(ctx.surf, cx, cy, lbl_r - 8, 1, th.border, th.bg);
    if (lbl_r >= 48) {
        const top_lbl = if (app.currentTrack()) |tr| (if (tr.codec.isDsd()) "DSD" else if (tr.codec.isLossless()) "HI-RES" else "AUDIO") else "AUDIO";
        txt(ctx, Rect.init(@intCast(cx - lbl_r + 8), @intCast(cy - lbl_r + 16), @intCast((lbl_r - 8) * 2), 22), .caption, top_lbl, .center, th.ink, th.bg);
    }
    ui_gfx.fillCircleAA(ctx.surf, cx, cy, @max(@divTrunc(lbl_r, 6), 6), vinyl_black, th.bg);
    ui_gfx.fillCircleAA(ctx.surf, cx, cy, 4, th.bg, vinyl_black);
}

noinline fn drawNowPlaying(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    drawVinylSleeve(app, ctx, lo.np_art);
    if (app.currentTrack()) |tr| {
        const title_role: FontRole = if (lo.compact) .body else .display;
        const sub_role: FontRole = if (lo.compact) .caption else .body;
        txt(ctx, lo.np_title, title_role, tr.title(), .center, th.ink, th.bg);
        var sub_buf: [112]u8 = undefined;
        txt(ctx, lo.np_subtitle, sub_role, formatTrackSubtitle(tr, &sub_buf), .center, th.muted, th.bg);
        var bbuf: [44]u8 = undefined;
        var brbuf: [24]u8 = undefined;
        pill(ctx, lo.np_badges[0], .caption, formatHiResBadge(tr, &bbuf), true, th.accent, th.accent_fg);
        pill(ctx, lo.np_badges[1], .caption, formatBitrateBadge(app, tr, &brbuf), false, th.border_strong, th.bg);
    } else {
        txt(ctx, lo.np_title, if (lo.compact) .body else .display, "Not Playing", .center, th.muted, th.bg);
    }
    const pct: u8 = if (app.duration_ms > 0) @intCast(@min((@as(u64, app.position_ms) * 100) / app.duration_ms, 100)) else 0;
    ui_gfx.drawSlider(ctx.surf, lo.np_scrubber, pct, th.accent, th.bg, th.track);
    var t_pos: [16]u8 = undefined;
    var t_dur: [16]u8 = undefined;
    const t_role: FontRole = if (lo.compact) .caption else .body;
    txt(ctx, lo.np_time_pos, t_role, formatElapsed(app.position_ms, app.duration_ms, &t_pos), .left, th.ink, th.bg);
    if (!lo.np_track_count.isEmpty() and app.queue_len > 0) {
        var qbuf: [32]u8 = undefined;
        var qw = ui_gfx.fmt.SliceWriter.init(&qbuf);
        qw.writeSlice("TRACK ");
        qw.writeUint(app.queue_index + 1);
        qw.writeSlice(" / ");
        qw.writeUint(app.queue_len);
        txt(ctx, lo.np_track_count, .caption, qw.written(), .center, th.muted, th.bg);
    }
    txt(ctx, lo.np_time_dur, t_role, formatDurationOrDash(app.duration_ms, &t_dur), .right, th.muted, th.bg);
    if (!lo.np_shuffle.isEmpty()) {
        const sh_fill = if (app.shuffle) th.accent else th.surface;
        const sh_fg = if (app.shuffle) th.accent_fg else th.muted;
        ui_gfx.drawCardElevated(ctx.surf, lo.np_shuffle, lo.np_shuffle.h / 2, sh_fill, th.border_strong, if (app.shuffle) th.card_elevation else 1);
        ui_gfx.drawIcon(ctx.surf, .shuffle, lo.np_shuffle.x +| (lo.np_shuffle.w -| 28) / 2, lo.np_shuffle.y +| (lo.np_shuffle.h -| 28) / 2, 28, sh_fg, sh_fill);
    }
    if (!lo.np_repeat.isEmpty()) {
        const rp_on = (app.repeat != .off);
        const rp_fill = if (rp_on) th.accent else th.surface;
        const rp_fg = if (rp_on) th.accent_fg else th.muted;
        ui_gfx.drawCardElevated(ctx.surf, lo.np_repeat, lo.np_repeat.h / 2, rp_fill, th.border_strong, if (rp_on) th.card_elevation else 1);
        const ix: u16 = lo.np_repeat.x +| (if (rp_on) @as(u16, 18) else (lo.np_repeat.w -| 28) / 2);
        ui_gfx.drawIcon(ctx.surf, .repeat, ix, lo.np_repeat.y +| (lo.np_repeat.h -| 28) / 2, 28, rp_fg, rp_fill);
        if (app.repeat == .one or app.repeat == .all) {
            txt(ctx, Rect.init(lo.np_repeat.x +| 50, lo.np_repeat.y, 24, lo.np_repeat.h), .caption, if (app.repeat == .one) "1" else "A", .center, rp_fg, rp_fill);
        }
    }
    if (!lo.np_prev.isEmpty()) {
        const pr = if (lo.compact) lo.np_prev else lo.np_prev.insetXY(24, 2);
        ui_gfx.drawCardElevated(ctx.surf, pr, pr.h / 2, th.bg, th.border_strong, 1);
        const isz: u16 = if (lo.compact) 24 else 30;
        if (pr.w >= 120) {
            ui_gfx.drawIcon(ctx.surf, .prev, pr.x +| 24, pr.y +| (pr.h -| isz) / 2, isz, th.ink, th.bg);
            txt(ctx, Rect.init(pr.x +| 60, pr.y, pr.w -| 72, pr.h), .caption, "PREV", .left, th.ink, th.bg);
        } else {
            ui_gfx.drawIcon(ctx.surf, .prev, pr.x +| (pr.w -| isz) / 2, pr.y +| (pr.h -| isz) / 2, isz, th.ink, th.bg);
        }
    }
    if (!lo.np_play_pause.isEmpty()) {
        const pcx: i32 = @intCast(lo.np_play_pause.x + lo.np_play_pause.w / 2);
        const pcy: i32 = @intCast(lo.np_play_pause.y + lo.np_play_pause.h / 2);
        const rad: i32 = if (lo.compact) @min(@as(i32, lo.np_play_pause.h / 2) - 2, 26) else 42;
        ui_gfx.fillCircleAA(ctx.surf, pcx + 2, pcy + 3, rad + 2, th.shadow_tint, th.bg);
        ui_gfx.fillCircleAA(ctx.surf, pcx, pcy, rad, th.accent, th.bg);
        ui_gfx.strokeCircleAA(ctx.surf, pcx, pcy, @max(rad - 5, 4), 1, Color.blend(th.accent_fg, th.accent, 64), th.accent);
        const isz: u16 = if (lo.compact) 24 else 36;
        ui_gfx.drawIcon(
            ctx.surf,
            if (app.playback == .playing) .pause else .play,
            @intCast(@max(pcx - @as(i32, isz / 2), 0)),
            @intCast(@max(pcy - @as(i32, isz / 2), 0)),
            isz,
            th.accent_fg,
            th.accent,
        );
    }
    if (!lo.np_next.isEmpty()) {
        const nr = if (lo.compact) lo.np_next else lo.np_next.insetXY(24, 2);
        ui_gfx.drawCardElevated(ctx.surf, nr, nr.h / 2, th.bg, th.border_strong, 1);
        const isz: u16 = if (lo.compact) 24 else 30;
        if (nr.w >= 120) {
            txt(ctx, Rect.init(nr.x +| 12, nr.y, nr.w -| 72, nr.h), .caption, "NEXT", .right, th.ink, th.bg);
            ui_gfx.drawIcon(ctx.surf, .next, nr.right() -| 24 -| isz, nr.y +| (nr.h -| isz) / 2, isz, th.ink, th.bg);
        } else {
            ui_gfx.drawIcon(ctx.surf, .next, nr.x +| (nr.w -| isz) / 2, nr.y +| (nr.h -| isz) / 2, isz, th.ink, th.bg);
        }
    }
    render_sheets.drawNowPlayingExtras(app, ctx, lo);
    if (!lo.np_vol_card.isEmpty()) drawVolumeConsole(app, ctx, lo);
}

noinline fn drawVolumeConsole(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const card = lo.np_vol_card;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    const vol = app.dsp_state.volume;
    const pm: u16 = if (vol.muted) 0 else @intCast((@as(u32, @min(vol.step, dap_dsp.VolumeControl.max_step)) * 1000) / dap_dsp.VolumeControl.max_step);
    if (!lo.np_vol_dial.isEmpty()) {
        const d = lo.np_vol_dial;
        const gcx: i32 = @intCast(d.x + d.w / 2);
        const gcy: i32 = @intCast(d.y + d.h / 2);
        const r_out: i32 = @min(@as(i32, @intCast(d.h / 2)) - 34, 108);
        if (r_out >= 48) {
            ui_gfx.drawArcGauge(ctx.surf, gcx, gcy, r_out, 14, -135, 270, pm, th.accent, th.track, th.surface);
            ui_gfx.fillCircleAA(ctx.surf, gcx, gcy, r_out - 20, th.bg, th.surface);
            ui_gfx.strokeCircleAA(ctx.surf, gcx, gcy, r_out - 20, 1, th.border, th.surface);
            txt(ctx, Rect.init(@intCast(@max(gcx - 68, 0)), @intCast(@max(gcy - 40, 0)), 136, 20), .caption, "VOLUME", .center, th.muted, th.bg);
            var vbuf: [16]u8 = undefined;
            txt(ctx, Rect.init(@intCast(@max(gcx - 76, 0)), @intCast(@max(gcy - 10, 0)), 152, 34), .body, vol.formatDb(&vbuf), .center, th.ink, th.bg);
            if (app.out_ctrl.fixed_line_out) {
                txt(ctx, Rect.init(@intCast(@max(gcx - 68, 0)), @intCast(@max(gcy + 28, 0)), 136, 20), .caption, "LINE OUT", .center, th.danger, th.bg);
            } else if (vol.limit_step < dap_dsp.VolumeControl.max_step) {
                const cap_lbl = if (vol.limit_step <= dap_dsp.VolumeControl.se_route_cap_step) "CAP -22 dB" else "CAP -12 dB";
                txt(ctx, Rect.init(@intCast(@max(gcx - 68, 0)), @intCast(@max(gcy + 28, 0)), 136, 20), .caption, cap_lbl, .center, th.muted, th.bg);
            }
            txt(ctx, Rect.init(@intCast(@max(gcx - r_out - 8, 0)), @intCast(@max(gcy + r_out - 20, 0)), 64, 20), .caption, "-99.5", .center, th.muted, th.surface);
            txt(ctx, Rect.init(@intCast(@max(gcx + r_out - 52, 0)), @intCast(@max(gcy + r_out - 20, 0)), 64, 20), .caption, "0.0", .center, th.muted, th.surface);
        }
    }
    if (!lo.np_vol_bar.isEmpty()) {
        const vb = lo.np_vol_bar;
        if (!lo.compact) {
            txt(ctx, Rect.init(vb.x, card.y +| 20, vb.w / 2, 24), .caption, "VOLUME", .left, th.muted, th.surface);
            const right_cap = if (app.out_ctrl.fixed_line_out) "FIXED LINE OUT 0 dB" else if (vol.limit_step <= dap_dsp.VolumeControl.se_route_cap_step) "SE CAP -22 dB" else if (vol.limit_step < dap_dsp.VolumeControl.max_step) "SAFE CAP -12 dB" else "0.5 dB STEPS";
            txt(ctx, Rect.init(vb.x +| vb.w / 2, card.y +| 20, vb.w -| vb.w / 2, 24), .caption, right_cap, .right, th.ink_soft, th.surface);
        }
        ui_gfx.drawProgressBar(ctx.surf, vb, pm, th.accent, th.bg, th.border_strong, false);
        if (!lo.compact) {
            // Linear dB ticks aligned exactly to the linear attenuation bar (0%, 25%, 50%, 75%, 100%).
            const ticks = [_][]const u8{ "-99.5", "-75", "-50", "-25", "0 dB" };
            const tw: u16 = 56;
            for (ticks, 0..) |tk, ti| {
                const tx: u16 = if (ti == 0)
                    vb.x
                else if (ti == 4)
                    vb.right() -| tw
                else
                    std.math.clamp(vb.x +| @as(u16, @intCast((@as(u32, vb.w) * ti) / 4)) -| (tw / 2), vb.x, vb.right() -| tw);
                txt(ctx, Rect.init(tx, vb.bottom() +| 4, tw, 20), .caption, tk, if (ti == 0) .left else if (ti == 4) .right else .center, th.muted, th.surface);
            }
        }
    }
    const btn_role: FontRole = if (lo.compact) .caption else .body;
    pill(ctx, lo.np_vol_btns[0], btn_role, "- 2 dB", false, th.border_strong, th.bg);
    pill(ctx, lo.np_vol_btns[1], btn_role, if (vol.muted) "UNMUTE" else "MUTE", vol.muted, th.accent, if (vol.muted) th.accent_fg else th.bg);
    pill(ctx, lo.np_vol_btns[2], btn_role, "+ 2 dB", false, th.border_strong, th.bg);
    if (!lo.np_vol_fine_btns[0].isEmpty()) {
        pill(ctx, lo.np_vol_fine_btns[0], .caption, "- 0.5 dB", false, th.muted, th.bg);
        pill(ctx, lo.np_vol_fine_btns[1], .caption, "+ 0.5 dB", false, th.muted, th.bg);
    }
    if (!lo.np_vol_path.isEmpty()) {
        const vp = lo.np_vol_path;
        ui_gfx.drawRule(ctx.surf, vp.x, vp.y, vp.w, th.border, false);
        var pbuf: [96]u8 = undefined;
        var pw = ui_gfx.fmt.SliceWriter.init(&pbuf);
        pw.writeSlice("EQ: ");
        pw.writeSlice(if (app.dsp_state.eq_enabled) app.dsp_state.preset.label() else "Bypass");
        pw.writeSlice("  \xC2\xB7  Crossfeed: ");
        pw.writeSlice(app.dsp_state.crossfeed.label());
        txt(ctx, Rect.init(vp.x, vp.y +| 14, vp.w, 26), .caption, pw.written(), .left, th.ink, th.surface);
        var p2buf: [96]u8 = undefined;
        const gain_lbl = if (app.out_ctrl.amp_mode == .desktop) "Desktop \xC2\xB7 High Gain" else "Portable \xC2\xB7 Low/Mid Gain";
        txt(ctx, Rect.init(vp.x, vp.y +| 44, vp.w, 26), .caption, fmtJoin(&p2buf, app.out_ctrl.route.label(), "  \xC2\xB7  ", gain_lbl), .left, th.muted, th.surface);
    }
}

pub fn interpSmooth(y0: i32, y1: i32, dx: i32, span: i32) i32 {
    if (span <= 0) return y0;
    const t: i32 = std.math.clamp(@divTrunc(dx * 256, span), 0, 256);
    const t2: i32 = (t * t) >> 8;
    const s: i32 = (t2 * (768 - 2 * t)) >> 8;
    return y0 + @divTrunc((y1 - y0) * s, 256);
}

noinline fn drawEqEditor(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    var pbuf: [32]u8 = undefined;
    var xbuf: [32]u8 = undefined;
    var lbuf: [32]u8 = undefined;
    pill(ctx, lo.eq_pills[0], .caption, fmtJoin(&pbuf, "Preset: ", "", app.dsp_state.preset.label()), false, th.border_strong, th.surface);
    pill(ctx, lo.eq_pills[1], .caption, fmtJoin(&xbuf, "Crossfeed: ", "", app.dsp_state.crossfeed.shortLabel()), app.dsp_state.crossfeed != .off, th.accent, if (app.dsp_state.crossfeed != .off) th.accent_fg else th.bg);
    pill(ctx, lo.eq_pills[2], .caption, fmtJoin(&lbuf, "Loudness: ", "", app.dsp_state.loudness.label()), app.dsp_state.loudness != .off, th.accent, if (app.dsp_state.loudness != .off) th.accent_fg else th.bg);
    pill(ctx, lo.eq_pills[3], .caption, if (app.dsp_state.eq_enabled) "EQ ON" else "EQ BYPASS", app.dsp_state.eq_enabled, th.accent, if (app.dsp_state.eq_enabled) th.accent_fg else th.bg);
    const ch = lo.eq_chart;
    if (ch.w < 40 or ch.h < 40) return;
    const col_w: u16 = ch.w / @as(u16, dap_dsp.eq_band_count);
    if (col_w == 0) return;
    const mid_y: u16 = ch.y + ch.h / 2;
    const q1_y: u16 = ch.y + ch.h / 4;
    const q3_y: u16 = ch.y + (ch.h * 3) / 4;
    if (!lo.eq_axis_col.isEmpty()) {
        const ax = lo.eq_axis_col;
        const db_lbls = if (lo.compact) [5][]const u8{ "+12", "+6", "0 dB", "-6", "-12" } else [5][]const u8{ "+12 dB", "+6 dB", "0 dB", "-6 dB", "-12 dB" };
        txt(ctx, Rect.init(ax.x, ch.y +| 2, ax.w, 22), .caption, db_lbls[0], .right, th.ink_soft, th.bg);
        txt(ctx, Rect.init(ax.x, q1_y -| 11, ax.w, 22), .caption, db_lbls[1], .right, th.muted, th.bg);
        txt(ctx, Rect.init(ax.x, mid_y -| 11, ax.w, 22), .caption, db_lbls[2], .right, th.ink, th.bg);
        txt(ctx, Rect.init(ax.x, q3_y -| 11, ax.w, 22), .caption, db_lbls[3], .right, th.muted, th.bg);
        txt(ctx, Rect.init(ax.x, ch.bottom() -| 24, ax.w, 22), .caption, db_lbls[4], .right, th.ink_soft, th.bg);
    }
    ui_gfx.drawCardElevated(ctx.surf, ch, th.radius_card, th.bg, th.border_strong, th.card_elevation);
    const sel_b: usize = @min(app.dsp_state.selected_band, dap_dsp.eq_band_count - 1);
    if (col_w > 10) {
        fillAreaTone(ctx, Rect.init(ch.x +| @as(u16, @intCast(sel_b)) *| col_w +| 3, ch.y +| 6, col_w -| 6, ch.h -| 12), 24);
    }
    var gx: u16 = ch.x +| 12;
    while (gx +| 8 < ch.right() -| 12) : (gx += 14) {
        ctx.surf.hline(gx, q1_y, 6, th.border);
        ctx.surf.hline(gx, q3_y, 6, th.border);
    }
    ctx.surf.fillRect(Rect.init(ch.x +| 6, mid_y, ch.w -| 12, 2), th.muted);
    const half_h: u16 = (ch.h / 2) -| 18;
    var pts_x: [dap_dsp.eq_band_count]i32 = undefined;
    var pts_y: [dap_dsp.eq_band_count]i32 = undefined;
    for (0..dap_dsp.eq_band_count) |b| {
        const gain: i32 = std.math.clamp(@as(i32, app.dsp_state.bands_half_db[b]), -@as(i32, dap_dsp.eq_max_half_db), @as(i32, dap_dsp.eq_max_half_db));
        pts_x[b] = @intCast(ch.x +| @as(u16, @intCast(b)) *| col_w +| col_w / 2);
        pts_y[b] = @as(i32, @intCast(mid_y)) - @divTrunc(gain * @as(i32, half_h), dap_dsp.eq_max_half_db);
        ctx.surf.vline(@intCast(@max(pts_x[b], 0)), ch.y +| 12, ch.h -| 24, if (b == sel_b) th.muted else th.track);
    }
    const fill_alpha: u8 = if (app.dsp_state.eq_enabled) 88 else 36;
    for (0..dap_dsp.eq_band_count - 1) |b| {
        const x0 = pts_x[b];
        const x1 = pts_x[b + 1];
        const span = @max(x1 - x0, 1);
        var sx: i32 = x0;
        while (sx < x1) : (sx += 2) {
            const cy = interpSmooth(pts_y[b], pts_y[b + 1], sx - x0, span);
            const top_i = @min(cy, @as(i32, @intCast(mid_y)));
            const bot_i = @max(cy, @as(i32, @intCast(mid_y)));
            if (bot_i > top_i and sx >= 0) {
                fillAreaTone(ctx, Rect.init(@intCast(sx), @intCast(@max(top_i, 0)), 2, @intCast(@min(bot_i - top_i, @as(i32, ch.h)))), fill_alpha);
            }
        }
    }
    const curve_fg = if (app.dsp_state.eq_enabled) th.accent else th.muted;
    const curve_t: u8 = if (app.dsp_state.eq_enabled) 3 else 2;
    for (0..dap_dsp.eq_band_count - 1) |b| {
        const x0 = pts_x[b];
        const x1 = pts_x[b + 1];
        const span = @max(x1 - x0, 1);
        var prev_x = x0;
        var prev_y = pts_y[b];
        var step: i32 = 1;
        while (step <= 4) : (step += 1) {
            const nx = if (step == 4) x1 else x0 + @divTrunc(span * step, 4);
            const ny = interpSmooth(pts_y[b], pts_y[b + 1], nx - x0, span);
            ui_gfx.drawLineAA(ctx.surf, prev_x, prev_y, nx, ny, curve_t, curve_fg, th.bg);
            prev_x = nx;
            prev_y = ny;
        }
    }
    for (0..dap_dsp.eq_band_count) |b| {
        const selected = (b == sel_b);
        const hbg = if (selected) th.surface else th.bg;
        const r_sel: i32 = if (lo.compact) 10 else 14;
        const r_unsel: i32 = if (lo.compact) 6 else 9;
        if (selected) {
            ui_gfx.fillCircleAA(ctx.surf, pts_x[b], pts_y[b], r_sel, th.accent, hbg);
            ui_gfx.fillCircleAA(ctx.surf, pts_x[b], pts_y[b], @max(@divTrunc(r_sel, 3), 3), th.accent_fg, th.accent);
        } else {
            ui_gfx.fillCircleAA(ctx.surf, pts_x[b], pts_y[b], r_unsel, th.bg, hbg);
            ui_gfx.strokeCircleAA(ctx.surf, pts_x[b], pts_y[b], r_unsel, if (lo.compact) 2 else 3, curve_fg, hbg);
            ui_gfx.fillCircleAA(ctx.surf, pts_x[b], pts_y[b], 2, curve_fg, th.bg);
        }
        const lr = lo.eq_freq_labels[b];
        if (!lr.isEmpty()) {
            var fbuf: [8]u8 = undefined;
            var fw = ui_gfx.fmt.SliceWriter.init(&fbuf);
            const hz = dap_dsp.eq_band_hz[b];
            if (hz >= 1000) {
                fw.writeUint(hz / 1000);
                fw.writeByte('k');
            } else {
                fw.writeUint(hz);
            }
            const flbl = fw.written();
            if (selected and lr.w >= 24) {
                ui_gfx.fillRoundedRect(ctx.surf, lr, @min(th.radius_pill, lr.h / 2), th.accent);
                txt(ctx, lr, .caption, flbl, .center, th.accent_fg, th.accent);
            } else {
                txt(ctx, lr, .caption, flbl, .center, th.ink_soft, th.bg);
            }
        }
    }
    if (!lo.eq_info_card.isEmpty()) {
        const ic = lo.eq_info_card;
        const g_half: i32 = app.dsp_state.bands_half_db[sel_b];
        const abs_h: u32 = @intCast(@abs(g_half));
        var dbuf: [48]u8 = undefined;
        var dw = ui_gfx.fmt.SliceWriter.init(&dbuf);
        dw.writeUint(dap_dsp.eq_band_hz[sel_b]);
        dw.writeSlice(" Hz   ");
        dw.writeByte(if (g_half > 0) '+' else if (g_half < 0) '-' else ' ');
        dw.writeUint(abs_h / 2);
        dw.writeByte('.');
        dw.writeByte(if ((abs_h & 1) == 1) '5' else '0');
        dw.writeSlice(" dB");
        const pre_abs: u32 = @intCast(@abs(@as(i32, app.dsp_state.preamp_half_db)));
        const rg_h: i32 = app.dsp_state.replaygain_preamp_half_db;
        const rg_abs: u32 = @intCast(@abs(rg_h));
        var prebuf: [64]u8 = undefined;
        var prew = ui_gfx.fmt.SliceWriter.init(&prebuf);
        prew.writeSlice("EQ HEADROOM -");
        prew.writeUint(pre_abs / 2);
        prew.writeByte('.');
        prew.writeByte(if ((pre_abs & 1) == 1) '5' else '0');
        prew.writeSlice(" dB | RG ");
        prew.writeByte(if (rg_h > 0) '+' else if (rg_h < 0) '-' else ' ');
        prew.writeUint(rg_abs / 2);
        prew.writeByte('.');
        prew.writeByte(if ((rg_abs & 1) == 1) '5' else '0');
        prew.writeSlice(" dB");
        ui_gfx.drawCardElevated(ctx.surf, ic, th.radius_card, th.surface, th.border_strong, th.card_elevation);
        const tw = if (!lo.eq_fine_btns[0].isEmpty()) lo.eq_fine_btns[0].x -| ic.x -| 36 else ic.w -| 32;
        txt(ctx, Rect.init(ic.x +| 20, ic.y +| (if (lo.compact) @as(u16, 12) else 24), tw, 36), if (lo.compact) .body else .heading, dw.written(), .left, th.ink, th.surface);
        txt(ctx, Rect.init(ic.x +| 20, ic.y +| (if (lo.compact) @as(u16, 46) else 70), tw, 24), .caption, prew.written(), .left, th.muted, th.surface);
        pill(ctx, lo.eq_fine_btns[0], .body, "-0.5", false, th.border_strong, th.bg);
        pill(ctx, lo.eq_fine_btns[1], .caption, "0 dB", false, th.muted, th.bg);
        pill(ctx, lo.eq_fine_btns[2], .body, "+0.5", false, th.border_strong, th.bg);
    }
    if (!lo.eq_preset_hdr.isEmpty()) {
        txt(ctx, lo.eq_preset_hdr, .caption, "QUICK PRESETS", .left, th.muted, th.bg);
        if (!lo.eq_peq_btns[0].isEmpty()) {
            const peq_lbls = [_][]const u8{ "Freq +", "Q +", "Type", "Reset Flat", "Save Custom" };
            for (peq_lbls, 0..) |pl, pi| {
                pill(ctx, lo.eq_peq_btns[pi], .caption, pl, false, th.border_strong, th.bg);
            }
        }
        const quick_presets = [_]dap_dsp.EqPreset{ .flat, .reference, .bass_boost, .vocal, .classical, .jazz, .rock, .electronic, .warm_tube };
        for (quick_presets, 0..) |pr, idx| {
            const active = (app.dsp_state.preset == pr);
            pill(ctx, lo.eq_presets[idx], .caption, pr.label(), active, th.accent, if (active) th.accent_fg else th.surface);
        }
    }
}

noinline fn drawBottomNav(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    ctx.surf.fillRect(lo.nav_bar, th.bg);
    ctx.surf.fillRect(Rect.init(lo.nav_bar.x, lo.nav_bar.y, lo.nav_bar.w, 2), th.border_strong);
    const labels = [_][]const u8{ "LIB", "PLAY", "EQ", "AMP", "REC" };
    const icons = [_]ui_gfx.IconKind{ .toc, .vinyl, .sliders, routeIconKind(app.out_ctrl.route), .vinyl };
    const isz: u16 = if (lo.compact) 20 else 24;
    const active_idx: usize = if (app.screen == .usb_dac) 3 else @backingInt(app.screen);
    const icon_off_y: u16 = if (lo.compact) 10 else 13;
    for (labels, 0..) |lbl, i| {
        const slot = lo.nav_tabs[i];
        if (slot.isEmpty()) continue;
        const active = (i == active_idx);
        if (active and slot.w > 16) {
            const box = slot.insetXY(if (lo.compact) 4 else 8, if (lo.compact) 5 else 8);
            ui_gfx.fillRoundedRect(ctx.surf, box, @min(th.radius_card, 12), th.accent);
            if (slot.w >= 40) {
                const ix = box.x +| (box.w -| isz) / 2;
                const iy = slot.y +| icon_off_y;
                if (i == 4) {
                    drawRecDotIcon(ctx.surf, ix, iy, isz, th.accent_fg, th.accent);
                } else {
                    ui_gfx.drawIcon(ctx.surf, icons[i], ix, iy, isz, th.accent_fg, th.accent);
                }
            }
            txt(ctx, Rect.init(box.x, slot.y +| icon_off_y +| isz +| 4, box.w, box.bottom() -| (slot.y +| icon_off_y +| isz +| 6)), .caption, lbl, .center, th.accent_fg, th.accent);
        } else {
            if (i > 0 and i != active_idx + 1) ctx.surf.vline(slot.x, slot.y +| 14, slot.h -| 28, th.border);
            if (slot.w >= 40) {
                const ix = slot.x +| (slot.w -| isz) / 2;
                const iy = slot.y +| icon_off_y;
                if (i == 4) {
                    drawRecDotIcon(ctx.surf, ix, iy, isz, th.ink_soft, th.bg);
                } else {
                    ui_gfx.drawIcon(ctx.surf, icons[i], ix, iy, isz, th.ink_soft, th.bg);
                }
            }
            txt(ctx, Rect.init(slot.x +| 2, slot.y +| icon_off_y +| isz +| 4, slot.w -| 4, 22), .caption, lbl, .center, th.muted, th.bg);
        }
    }
}

pub noinline fn drawModalScrim(surf: *Surface, _: Rect) void {
    ui_gfx.fillRectScrim(surf, Rect.init(0, 0, surf.width(), surf.height()));
}

test "dap renderer draws all 5 screens cleanly on gray4 (epaper_light) across full and compact viewports with zero OOB" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{
        .id = 1,
        .title = "Time",
        .artist = "Pink Floyd",
        .album = "DSOTM",
        .codec = .flac,
        .sample_rate_hz = 192_000,
        .bit_depth = 24,
        .duration_ms = 200_000,
        .has_cover_art = true,
    });

    const configs = [_]struct { w: u16, h: u16, fmt: ui_gfx.PixelFormat, th: ui_gfx.Theme }{
        .{ .w = 1072, .h = 1344, .fmt = .gray4, .th = ui_gfx.Theme.epaper_light },
        .{ .w = 480, .h = 760, .fmt = .gray4, .th = ui_gfx.Theme.epaper_light },
    };

    for (configs) |cfg| {
        const fb_bytes = Surface.bytesPerRow(cfg.w, cfg.fmt) * cfg.h;
        const buf = try std.testing.allocator.alloc(u8, fb_bytes);
        defer std.testing.allocator.free(buf);
        var surf = Surface.init(cfg.w, cfg.h, buf, cfg.fmt);
        const ctx = RenderCtx{ .surf = &surf, .theme = &cfg.th };

        dap.screen = .library;
        _ = draw(&dap, ctx);
        const crc_lib = surf.crc32();

        dap.handleAction(.{ .open_track_action_sheet = 1 });
        _ = draw(&dap, ctx);
        const crc_sheet = surf.crc32();
        try std.testing.expect(crc_sheet != crc_lib);

        dap.handleAction(.track_action_info);
        _ = draw(&dap, ctx);
        const crc_info = surf.crc32();
        try std.testing.expect(crc_info != crc_sheet);
        dap.handleAction(.dismiss_track_modal);

        dap.handleAction(.{ .play_track_id = 1 });
        dap.tick(50_000);
        _ = draw(&dap, ctx);
        const crc_play = surf.crc32();

        dap.handleAction(.{ .open_screen = .eq_editor });
        dap.handleAction(.{ .apply_eq_preset = .bass_boost });
        _ = draw(&dap, ctx);
        const crc_eq = surf.crc32();

        dap.handleAction(.{ .open_screen = .output_amp });
        dap.handleAction(.{ .select_amp_mode = .desktop });
        _ = draw(&dap, ctx);
        const crc_out = surf.crc32();

        // Changing DAC filter & populating live SNR / BLE telemetry updates rendered frame.
        dap.handleAction(.cycle_dac_filter);
        _ = draw(&dap, ctx);
        const crc_out_filt = surf.crc32();
        try std.testing.expect(crc_out != crc_out_filt);

        dap.handleAction(.{ .select_output_route = .bluetooth });
        dap.updateSignalTelemetry(.{
            .rms_dbfs_dc = -142,
            .noise_floor_dbfs_dc = -1107,
            .clock_locked = true,
            .underrun_count = 0,
            .dc_fault_count = 0,
            .bt_rssi_dbm = -58,
            .bt_snr_db = 30,
            .bt_bitrate_kbps = 990,
        });
        _ = draw(&dap, ctx);
        const crc_out_ble = surf.crc32();
        try std.testing.expect(crc_out_ble != crc_out_filt);

        dap.recorder.attachBackend(false);
        dap.handleAction(.{ .open_screen = .recorder });
        _ = draw(&dap, ctx);
        const crc_rec_unattached = surf.crc32();

        dap.recorder.attachBackend(true);
        dap.handleAction(.recorder_start);
        _ = draw(&dap, ctx);
        const crc_rec_armed = surf.crc32();
        try std.testing.expect(crc_rec_armed != crc_rec_unattached);

        dap.feedRecorderPeak(1000, -140);
        _ = draw(&dap, ctx);
        const crc_rec = surf.crc32();
        try std.testing.expect(crc_rec != crc_rec_armed);

        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        try std.testing.expect(crc_lib != crc_play);
        try std.testing.expect(crc_play != crc_eq);
        try std.testing.expect(crc_eq != crc_out);
        try std.testing.expect(crc_out != crc_rec);
    }
}

test "dap renderer handles empty library, browse tab filtering, null telemetry, and narrow canvases safely" {
    var dap = dap_app.DapApp.init();
    var buf: [(1072 * 1344) / 2]u8 = undefined;
    var surf = Surface.init(1072, 1344, &buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    _ = draw(&dap, ctx);
    const crc_empty = surf.crc32();
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

    try dap.lib.addTrack(.{ .id = 1, .title = "Short", .artist = "--", .album = "MicroSD", .duration_ms = 170, .has_cover_art = true });
    var sub_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("MicroSD", formatTrackSubtitle(dap.lib.findTrack(1).?, &sub_buf));
    var dur_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0:00.2", formatDurationOrDash(170, &dur_buf));
    try std.testing.expectEqualStrings("--:--", formatDurationOrDash(0, &dur_buf));

    _ = draw(&dap, ctx);
    const crc_artists = surf.crc32();
    try std.testing.expect(crc_artists != crc_empty);
    dap.handleAction(.{ .select_browse_tab = .audiobooks });
    _ = draw(&dap, ctx);
    const crc_ab_empty = surf.crc32();
    try std.testing.expect(crc_ab_empty != crc_artists);

    dap.handleAction(.{ .play_track_id = 1 });
    dap.position_ms = 999_999;
    dap.dsp_state.bands_half_db[0] = std.math.minInt(i8);
    dap.dsp_state.bands_half_db[1] = std.math.maxInt(i8);
    dap.out_ctrl.active_lockout = .se_headphone_hv_blocked;
    dap.recorder.attachBackend(true);
    dap.recorder.peak_dbfs_tenths = std.math.minInt(i16);

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
        .{ .w = 240, .h = 320 },
    };
    const screens = [_]dap_app.Screen{ .library, .now_playing, .eq_editor, .output_amp, .recorder };

    for (dims) |d| {
        const buf_len = Surface.bytesPerRow(d.w, .gray4) * d.h;
        const dbuf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(dbuf);
        var dsurf = Surface.init(d.w, d.h, dbuf, .gray4);
        const dctx = RenderCtx{ .surf = &dsurf, .theme = &ui_gfx.Theme.epaper_light };
        for (screens) |scr| {
            dap.screen = scr;
            _ = draw(&dap, dctx);
        }
        dap.recorder.peak_dbfs_tenths = std.math.maxInt(i16);
        dap.screen = .recorder;
        _ = draw(&dap, dctx);
        try std.testing.expectEqual(@as(u32, 0), dsurf.oob_writes);
    }
}

test "dap renderer epaper_light preserves paper background and high foreground contrast on all 5 tabs" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{
        .id = 1,
        .title = "So What",
        .artist = "Miles Davis",
        .album = "Kind of Blue",
        .codec = .wav,
        .sample_rate_hz = 48_000,
        .bit_depth = 16,
        .duration_ms = 180_000,
        .has_cover_art = true,
    });
    dap.handleAction(.{ .play_track_id = 1 });
    dap.recorder.attachBackend(true);
    dap.handleAction(.recorder_start);
    dap.feedRecorderPeak(500, -120);
    dap.updateSignalTelemetry(.{
        .rms_dbfs_dc = -140,
        .peak_dbfs_dc = -12,
        .noise_floor_dbfs_dc = -980,
        .snr_db_dc = 840,
        .clock_locked = true,
    });

    const w: u16 = 1072;
    const h: u16 = 1344;
    const fb_len = Surface.bytesPerRow(w, .gray4) * h;
    const light_buf = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(light_buf);

    const screens = [_]dap_app.Screen{ .library, .now_playing, .eq_editor, .output_amp, .recorder };
    var prev_crc: u32 = 0;
    for (screens) |scr| {
        dap.screen = scr;
        var s_light = Surface.init(w, h, light_buf, .gray4);
        _ = draw(&dap, .{ .surf = &s_light, .theme = &ui_gfx.Theme.epaper_light });
        try std.testing.expectEqual(@as(u32, 0), s_light.oob_writes);
        try std.testing.expect(s_light.crc32() != prev_crc);
        prev_crc = s_light.crc32();

        var dark_px: usize = 0;
        var bright_px: usize = 0;
        for (light_buf) |byte| {
            const hi: u4 = @truncate(byte >> 4);
            const lo: u4 = @truncate(byte & 0x0F);
            if (hi <= 3) dark_px += 1;
            if (lo <= 3) dark_px += 1;
            if (hi >= 12) bright_px += 1;
            if (lo >= 12) bright_px += 1;
        }
        const total_px: usize = @as(usize, w) * @as(usize, h);
        try std.testing.expect(bright_px * 2 > total_px);
        try std.testing.expect(dark_px > 2000);
    }
}

test "formatMmSs renders H:MM:SS for >=1h podcasts and drawVinylSleeve blits cover_art pixels (RA8FW-2362/2363)" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("5:05", formatMmSs(305_000, &buf));
    try std.testing.expectEqualStrings("1:01:01", formatMmSs(3_661_000, &buf));
    try std.testing.expectEqualStrings("3:00:00", formatMmSs(10_800_000, &buf));

    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 55, .title = "Cover Track", .artist = "A", .album = "B", .duration_ms = 60_000 });
    dap.handleAction(.{ .play_track_id = 55 });

    // Render without cover art vs with solid dark cover art; pixels inside art rect must differ.
    var fb_a: [160 * 320]u8 = @splat(0xFF);
    var fb_b: [160 * 320]u8 = @splat(0xFF);
    var surf_a = Surface.init(320, 320, &fb_a, .gray4);
    var surf_b = Surface.init(320, 320, &fb_b, .gray4);
    const th = ui_gfx.Theme.epaper_light;
    const ctx_a = RenderCtx{ .surf = &surf_a, .theme = &th };
    const ctx_b = RenderCtx{ .surf = &surf_b, .theme = &th };
    const art_r = Rect.init(10, 10, 280, 280);
    drawVinylSleeve(&dap, ctx_a, art_r);

    var cov_pix: [16 * 8]u8 = @splat(0x11); // solid dark gray4 (1)
    dap.cover_art = .{
        .track_id = 55,
        .available = true,
        .width_px = 16,
        .height_px = 16,
        .stride_bytes = 8,
        .pixels_gray4 = &cov_pix,
    };
    drawVinylSleeve(&dap, ctx_b, art_r);
    try std.testing.expect(!std.mem.eql(u8, &fb_a, &fb_b));
}
