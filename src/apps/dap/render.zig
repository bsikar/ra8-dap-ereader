//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Display-agnostic concrete Audiophile DAP renderer backed by `ui_gfx.RenderCtx`,
//! baked 4-bit AA Liberation 2 fonts, semantic `Theme` tokens, and single-source
//! `layout.zig` geometry. Zero `anytype`, zero raw `u4` pixel coupling.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_lib = @import("library.zig");
const dap_out = @import("output.zig");
const dap_layout = @import("layout.zig");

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

pub fn draw(app: *const dap_app.DapApp, ctx: RenderCtx) RenderStats {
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
        .output_amp => drawOutputAmp(app, ctx, &lo),
        .recorder => drawRecorder(app, ctx, &lo),
    }
    drawBottomNav(app, ctx, &lo);
    if (app.track_modal != .none) drawTrackModal(app, ctx, &lo);
    return .{ .screen = app.screen, .primitives = 1 };
}

fn txt(ctx: RenderCtx, r: Rect, role: FontRole, s: []const u8, align_h: TextAlign, fg: Color, bg: Color) void {
    if (r.isEmpty() or s.len == 0) return;
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(role), r, s, align_h, fg, bg);
}

fn pill(ctx: RenderCtx, r: Rect, role: FontRole, s: []const u8, filled: bool, fg: Color, bg: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const rad = @min(ctx.theme.radius_pill, r.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, if (filled) fg else bg);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, fg);
    const pad: u16 = @min(10, r.w / 6);
    txt(ctx, r.insetXY(pad, 0), role, s, .center, if (filled) bg else fg, if (filled) fg else bg);
}

fn fillAreaTone(ctx: RenderCtx, r: Rect, alpha_accent: u8) void {
    if (r.isEmpty()) return;
    const blended = Color.blend(ctx.theme.accent, ctx.theme.bg, alpha_accent);
    ui_gfx.fillRectDither(ctx.surf, r, blended.toGray8());
}

fn formatMmSs(ms: u32, buf: []u8) []const u8 {
    const total_s = ms / 1000;
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ total_s / 60, total_s % 60 }) catch "0:00";
}

fn formatHiResBadge(tr: *const dap_lib.TrackMeta, out: []u8) []const u8 {
    if (tr.codec.isDsd()) {
        return std.fmt.bufPrint(out, "{s} \xC2\xB7 {d}.{d}MHz/1-bit", .{
            tr.codec.label(), tr.sample_rate_hz / 1_000_000, (tr.sample_rate_hz % 1_000_000) / 100_000,
        }) catch out[0..0];
    }
    const khz_w = tr.sample_rate_hz / 1000;
    const khz_f = (tr.sample_rate_hz % 1000) / 100;
    if (khz_f == 0) {
        return std.fmt.bufPrint(out, "{s} \xC2\xB7 {d}kHz/{d}-bit", .{ tr.codec.label(), khz_w, tr.bit_depth }) catch out[0..0];
    }
    return std.fmt.bufPrint(out, "{s} \xC2\xB7 {d}.{d}kHz/{d}-bit", .{ tr.codec.label(), khz_w, khz_f, tr.bit_depth }) catch out[0..0];
}

fn drawTopHeader(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    ui_gfx.fillRectDither(ctx.surf, lo.header, th.surface.toGray8());
    ctx.surf.fillRect(Rect.init(lo.header.x, lo.header.bottom() -| 2, lo.header.w, 2), th.border_strong);

    const hdr_icon: ui_gfx.IconKind = switch (app.screen) {
        .library => .toc,
        .now_playing => .vinyl,
        .eq_editor => .sliders,
        .output_amp => if (app.out_ctrl.route == .bal_4_4mm) .jack_44 else .jack_35,
        .recorder => .music,
    };
    const title = switch (app.screen) {
        .library => "MUSIC LIBRARY",
        .now_playing => "NOW PLAYING",
        .eq_editor => "10-BAND PARAMETRIC EQ",
        .output_amp => "OUTPUT & AMP STAGE",
        .recorder => "FIELD RECORDER",
    };
    if (!lo.header_icon.isEmpty()) {
        ui_gfx.drawIcon(ctx.surf, hdr_icon, lo.header_icon.x, lo.header_icon.y, lo.header_icon.w, th.ink, th.surface);
    }
    if (!lo.header_title.isEmpty()) {
        const role: FontRole = if (lo.compact) .body else .heading;
        txt(ctx, lo.header_title, role, title, .left, th.ink, th.surface);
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

fn drawLibraryRowCard(ctx: RenderCtx, lo: *const dap_layout.Layout, row_idx: usize, is_sel: bool, primary: []const u8, secondary: []const u8, badge_txt: ?[]const u8, right_sub: ?[]const u8) bool {
    const card = lo.libraryRowCard(row_idx);
    if (card.isEmpty() or card.w < 32) return false;
    const th = ctx.theme;
    const bg = if (is_sel) th.surface else th.bg;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, bg, if (is_sel) th.border_strong else th.border, if (is_sel) th.card_elevation else 1);
    if (is_sel) ui_gfx.fillRoundedRect(ctx.surf, Rect.init(card.x +| 1, card.y +| 10, 5, card.h -| 20), 2, th.accent);

    const disc_r: i32 = if (lo.compact) 16 else 21;
    const dcx: i32 = @as(i32, card.x) + disc_r + 16;
    const dcy: i32 = @as(i32, card.y) + @as(i32, card.h / 2);
    const disc_col = Color.fromRgb(18, 20, 24);
    ui_gfx.fillCircleAA(ctx.surf, dcx, dcy, disc_r, disc_col, bg);
    if (th.is_dark) ui_gfx.strokeCircleAA(ctx.surf, dcx, dcy, disc_r, 1, th.border, bg);
    ui_gfx.strokeCircleAA(ctx.surf, dcx, dcy, @max(disc_r - 6, 4), 1, th.muted, disc_col);
    ui_gfx.fillCircleAA(ctx.surf, dcx, dcy, @max(@divTrunc(disc_r, 3), 4), if (th.is_dark) th.ink_soft else th.surface, disc_col);
    ui_gfx.fillCircleAA(ctx.surf, dcx, dcy, 2, disc_col, if (th.is_dark) th.ink_soft else th.surface);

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

fn drawTrackListByIds(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout, ids: []const u32) usize {
    var shown: usize = 0;
    for (ids, 0..) |tid, row_idx| {
        const tr = app.lib.findTrack(tid) orelse continue;
        var sub_buf: [112]u8 = undefined;
        const sub_str = std.fmt.bufPrint(&sub_buf, "{s} \xC2\xB7 {s}", .{ tr.artist(), tr.album() }) catch tr.artist();
        var bbuf: [40]u8 = undefined;
        var dbuf: [16]u8 = undefined;
        const rsub = if (tr.is_audiobook)
            (std.fmt.bufPrint(&dbuf, "{d}%", .{tr.progressPercent()}) catch "")
        else
            formatMmSs(tr.duration_ms, &dbuf);
        if (!drawLibraryRowCard(ctx, lo, row_idx, row_idx == app.selected_index, tr.title(), sub_str, formatHiResBadge(tr, &bbuf), rsub)) break;
        shown += 1;
    }
    return shown;
}

fn drawLibrary(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const tabs = [_]dap_lib.BrowseTab{ .artists, .albums, .tracks, .folders, .cue_sheets, .playlists, .audiobooks };
    for (tabs, 0..) |tab, i| {
        const tr = lo.browse_tabs[i].insetXY(4, 5);
        if (tr.w < 12 or tr.h < 12) continue;
        const sel = (tab == app.browse_tab);
        const rad = @min(th.radius_pill, tr.h / 2);
        if (sel) {
            ui_gfx.fillRoundedRect(ctx.surf, tr, rad, th.accent);
            txt(ctx, tr.insetXY(4, 0), .caption, tab.label(), .center, th.accent_fg, th.accent);
        } else {
            ui_gfx.fillRoundedRect(ctx.surf, tr, rad, th.surface);
            ui_gfx.strokeRoundedRect(ctx.surf, tr, rad, 1, th.border);
            txt(ctx, tr.insetXY(4, 0), .caption, tab.label(), .center, th.muted, th.surface);
        }
    }
    if (lo.browse_rule_y > 0 and lo.viewport.w > 40) {
        ui_gfx.drawRule(ctx.surf, lo.lib_list.x, lo.browse_rule_y, lo.lib_list.w, th.border, false);
    }

    var item_count: usize = 0;
    var tmp_ids: [dap_lib.max_tracks]u32 = undefined;
    var tmp_names: [dap_lib.max_tracks][]const u8 = undefined;
    switch (app.browse_tab) {
        .artists => {
            const n = app.lib.collectUniqueArtists(&tmp_names);
            item_count = n;
            for (tmp_names[0..n], 0..) |art, row_idx| {
                const cnt = app.lib.collectTracksByArtist(art, &tmp_ids);
                var sbuf: [32]u8 = undefined;
                const sub = std.fmt.bufPrint(&sbuf, "{d} track(s)", .{cnt}) catch "";
                if (!drawLibraryRowCard(ctx, lo, row_idx, row_idx == app.selected_index, art, sub, "ARTIST", null)) break;
            }
        },
        .albums => {
            const n = app.lib.collectUniqueAlbums(null, &tmp_names);
            item_count = n;
            for (tmp_names[0..n], 0..) |alb, row_idx| {
                const cnt = app.lib.collectTracksByAlbum(alb, &tmp_ids);
                const first_art = if (cnt > 0) (if (app.lib.findTrack(tmp_ids[0])) |ft| ft.artist() else "") else "";
                var sbuf: [80]u8 = undefined;
                const sub = std.fmt.bufPrint(&sbuf, "{s} \xC2\xB7 {d} track(s)", .{ first_art, cnt }) catch first_art;
                if (!drawLibraryRowCard(ctx, lo, row_idx, row_idx == app.selected_index, alb, sub, "ALBUM", null)) break;
            }
        },
        .tracks => {
            const n = app.lib.collectMusicTracks(&tmp_ids);
            item_count = n;
            _ = drawTrackListByIds(app, ctx, lo, tmp_ids[0..n]);
        },
        .folders => {
            const n = app.lib.collectUniqueFolders(&tmp_names);
            item_count = n;
            for (tmp_names[0..n], 0..) |fld, row_idx| {
                const cnt = app.lib.collectTracksByFolder(fld, &tmp_ids);
                var sbuf: [32]u8 = undefined;
                const sub = std.fmt.bufPrint(&sbuf, "{d} file(s)", .{cnt}) catch "";
                if (!drawLibraryRowCard(ctx, lo, row_idx, row_idx == app.selected_index, fld, sub, "FOLDER", null)) break;
            }
        },
        .cue_sheets => {
            item_count = app.lib.cue_count;
            for (app.lib.cue_sheets[0..app.lib.cue_count], 0..) |*c, row_idx| {
                var sbuf: [32]u8 = undefined;
                const sub = std.fmt.bufPrint(&sbuf, "{d} track(s)", .{c.track_count}) catch "";
                if (!drawLibraryRowCard(ctx, lo, row_idx, row_idx == app.selected_index, c.title(), c.path(), "CUE", sub)) break;
            }
        },
        .playlists => {
            item_count = app.lib.playlist_count;
            for (app.lib.playlists[0..app.lib.playlist_count], 0..) |*pl, row_idx| {
                var sbuf: [32]u8 = undefined;
                const sub = std.fmt.bufPrint(&sbuf, "{d} track(s)", .{pl.track_count}) catch "";
                if (!drawLibraryRowCard(ctx, lo, row_idx, row_idx == app.selected_index, pl.name(), sub, "PLAYLIST", null)) break;
            }
        },
        .audiobooks => {
            const n = app.lib.collectAudiobooks(&tmp_ids);
            item_count = n;
            _ = drawTrackListByIds(app, ctx, lo, tmp_ids[0..n]);
        },
    }

    if (item_count == 0 and !lo.lib_empty_card.isEmpty()) {
        const ec = lo.lib_empty_card;
        const empty_msg = switch (app.browse_tab) {
            .cue_sheets => "No CUE sheets found",
            .playlists => "No playlists created",
            .audiobooks => "No audiobooks loaded",
            else => "No audio files loaded",
        };
        ui_gfx.drawCardElevated(ctx.surf, ec, th.radius_card, th.surface, th.border, 1);
        ui_gfx.drawIcon(ctx.surf, .vinyl, ec.x +| (ec.w -| 56) / 2, ec.y +| 22, 56, th.muted, th.surface);
        txt(ctx, Rect.init(ec.x +| 16, ec.y +| 90, ec.w -| 32, 32), .body, empty_msg, .center, th.muted, th.surface);
    }
}

fn drawVinylSleeve(app: *const dap_app.DapApp, ctx: RenderCtx, art: Rect) void {
    if (art.isEmpty()) return;
    const th = ctx.theme;
    const rad = @min(th.radius_card +| 6, art.w / 6);
    ui_gfx.drawCardElevated(ctx.surf, art, rad, th.surface, th.border_strong, @min(th.card_elevation +| 1, 3));
    if (art.w < 120) return;

    const inner = art.inset(if (art.w >= 260) 14 else 8);
    ui_gfx.fillRoundedRectDither(ctx.surf, inner, @max(rad -| 4, 6), th.surface_alt.toGray8());
    ui_gfx.strokeRoundedRect(ctx.surf, inner, @max(rad -| 4, 6), 1, th.border);

    // Industrial corner registration ticks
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
    const vinyl_black = Color.fromRgb(16, 18, 22);
    const groove_a = Color.fromRgb(40, 44, 50);
    const groove_b = Color.fromRgb(64, 68, 76);
    const sheen_lo = Color.fromRgb(96, 102, 112);
    const sheen_hi = Color.fromRgb(138, 144, 154);
    ui_gfx.fillCircleAA(ctx.surf, cx, cy, outer_r, vinyl_black, th.surface_alt);
    if (th.is_dark) ui_gfx.strokeCircleAA(ctx.surf, cx, cy, outer_r, 2, th.border, th.surface_alt);
    const lbl_r: i32 = @min(@max(@divTrunc(outer_r, 3) + 10, 32), outer_r - 12);
    const step_g: i32 = if (outer_r >= 120) 12 else 10;
    var gr: i32 = outer_r - 10;
    var gi: usize = 0;
    while (gr > lbl_r + 8) : ({
        gr -= step_g;
        gi += 1;
    }) {
        ui_gfx.strokeCircleAA(ctx.surf, cx, cy, gr, 1, if ((gi & 1) == 0) groove_a else groove_b, vinyl_black);
        ui_gfx.drawArcAA(ctx.surf, cx, cy, gr, 2, -50, 44, sheen_lo, vinyl_black);
        ui_gfx.drawArcAA(ctx.surf, cx, cy, gr, 2, 130, 44, sheen_lo, vinyl_black);
        ui_gfx.drawArcAA(ctx.surf, cx, cy, gr, 2, -36, 18, sheen_hi, sheen_lo);
        ui_gfx.drawArcAA(ctx.surf, cx, cy, gr, 2, 144, 18, sheen_hi, sheen_lo);
    }
    ui_gfx.fillCircleAA(ctx.surf, cx, cy, lbl_r, th.bg, vinyl_black);
    ui_gfx.strokeCircleAA(ctx.surf, cx, cy, lbl_r, 3, th.accent, vinyl_black);
    if (lbl_r >= 44) ui_gfx.strokeCircleAA(ctx.surf, cx, cy, lbl_r - 8, 1, th.border, th.bg);
    if (lbl_r >= 48) {
        const top_lbl = if (app.currentTrack()) |tr| (if (tr.codec.isDsd()) "DSD" else if (tr.codec.isLossless()) "HI-RES" else "AUDIO") else "AUDIO";
        txt(ctx, Rect.init(@intCast(cx - lbl_r + 8), @intCast(cy - lbl_r + 16), @intCast((lbl_r - 8) * 2), 22), .caption, top_lbl, .center, th.ink, th.bg);
    }
    const spindle_col = if (th.is_dark) th.ink_soft else vinyl_black;
    ui_gfx.fillCircleAA(ctx.surf, cx, cy, @max(@divTrunc(lbl_r, 6), 6), spindle_col, th.bg);
    ui_gfx.fillCircleAA(ctx.surf, cx, cy, 4, th.bg, spindle_col);
}

fn drawNowPlaying(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    drawVinylSleeve(app, ctx, lo.np_art);

    if (app.currentTrack()) |tr| {
        const title_role: FontRole = if (lo.compact) .body else .display;
        const sub_role: FontRole = if (lo.compact) .caption else .body;
        txt(ctx, lo.np_title, title_role, tr.title(), .center, th.ink, th.bg);
        var sub_buf: [112]u8 = undefined;
        const sub_str = std.fmt.bufPrint(&sub_buf, "{s} \xC2\xB7 {s}", .{ tr.artist(), tr.album() }) catch tr.artist();
        txt(ctx, lo.np_subtitle, sub_role, sub_str, .center, th.muted, th.bg);

        var bbuf: [44]u8 = undefined;
        pill(ctx, lo.np_badges[0], .caption, formatHiResBadge(tr, &bbuf), true, th.accent, th.accent_fg);
        pill(ctx, lo.np_badges[1], .caption, app.out_ctrl.route.label(), false, th.border_strong, th.bg);
    } else {
        txt(ctx, lo.np_title, if (lo.compact) .body else .display, "Not Playing", .center, th.muted, th.bg);
    }

    // AA Seek scrubber + timestamps
    const pct: u8 = if (app.duration_ms > 0) @intCast(@min((@as(u64, app.position_ms) * 100) / app.duration_ms, 100)) else 0;
    ui_gfx.drawSlider(ctx.surf, lo.np_scrubber, pct, th.accent, th.bg, th.track);

    var t_pos: [16]u8 = undefined;
    var t_dur: [16]u8 = undefined;
    const t_role: FontRole = if (lo.compact) .caption else .body;
    txt(ctx, lo.np_time_pos, t_role, formatMmSs(app.position_ms, &t_pos), .left, th.ink, th.bg);
    if (!lo.np_track_count.isEmpty() and app.queue_len > 0) {
        var qbuf: [32]u8 = undefined;
        const qstr = std.fmt.bufPrint(&qbuf, "TRACK {d} / {d}", .{ app.queue_index + 1, app.queue_len }) catch "";
        txt(ctx, lo.np_track_count, .caption, qstr, .center, th.muted, th.bg);
    }
    txt(ctx, lo.np_time_dur, t_role, formatMmSs(app.duration_ms, &t_dur), .right, th.muted, th.bg);

    // Shuffle / Repeat flanking toggles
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

    // PREV / Circular AA PLAY-PAUSE / NEXT transport cluster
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

    if (!lo.np_vol_card.isEmpty()) drawVolumeConsole(app, ctx, lo);
}

fn drawVolumeConsole(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const card = lo.np_vol_card;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.surface, th.border_strong, th.card_elevation);

    const vol = app.dsp_state.volume;
    const pm: u16 = if (vol.muted) 0 else @intCast((@as(u32, @min(vol.step, dap_dsp.VolumeControl.max_step)) * 1000) / dap_dsp.VolumeControl.max_step);

    // Rotary dB volume arc gauge (full viewport)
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
            if (vol.limit_step < dap_dsp.VolumeControl.max_step) {
                txt(ctx, Rect.init(@intCast(@max(gcx - 68, 0)), @intCast(@max(gcy + 28, 0)), 136, 20), .caption, "SE LIMIT", .center, th.muted, th.bg);
            }
            txt(ctx, Rect.init(@intCast(@max(gcx - r_out - 8, 0)), @intCast(@max(gcy + r_out - 20, 0)), 64, 20), .caption, "-99.5", .center, th.muted, th.surface);
            txt(ctx, Rect.init(@intCast(@max(gcx + r_out - 52, 0)), @intCast(@max(gcy + r_out - 20, 0)), 64, 20), .caption, "0.0", .center, th.muted, th.surface);
        }
    }
    if (!lo.np_vol_bar.isEmpty()) {
        const vb = lo.np_vol_bar;
        if (!lo.compact) {
            txt(ctx, Rect.init(vb.x, card.y +| 20, vb.w / 2, 24), .caption, "VOLUME", .left, th.muted, th.surface);
            txt(ctx, Rect.init(vb.x +| vb.w / 2, card.y +| 20, vb.w -| vb.w / 2, 24), .caption, app.out_ctrl.route.label(), .right, th.ink_soft, th.surface);
        }
        ui_gfx.drawProgressBar(ctx.surf, vb, pm, th.accent, th.bg, th.border_strong, false);
        if (!lo.compact) {
            const ticks = [_][]const u8{ "-99", "-60", "-30", "-12", "0 dB" };
            for (ticks, 0..) |tk, ti| {
                const tx = vb.x +| @as(u16, @intCast((@as(u32, vb.w -| 48) * ti) / 4));
                txt(ctx, Rect.init(tx, vb.bottom() +| 4, 48, 20), .caption, tk, if (ti == 0) .left else if (ti == 4) .right else .center, th.muted, th.surface);
            }
        }
    }
    const btn_role: FontRole = if (lo.compact) .caption else .body;
    pill(ctx, lo.np_vol_btns[0], btn_role, "- 2 dB", false, th.border_strong, th.bg);
    pill(ctx, lo.np_vol_btns[1], btn_role, if (vol.muted) "UNMUTE" else "MUTE", vol.muted, th.accent, if (vol.muted) th.accent_fg else th.bg);
    pill(ctx, lo.np_vol_btns[2], btn_role, "+ 2 dB", false, th.border_strong, th.bg);
    if (!lo.np_vol_path.isEmpty()) {
        const vp = lo.np_vol_path;
        ui_gfx.drawRule(ctx.surf, vp.x, vp.y, vp.w, th.border, false);
        var pbuf: [96]u8 = undefined;
        const eq_lbl = if (app.dsp_state.eq_enabled) app.dsp_state.preset.label() else "Bypass";
        const path1 = std.fmt.bufPrint(&pbuf, "EQ: {s}  \xC2\xB7  Crossfeed: {s}", .{ eq_lbl, app.dsp_state.crossfeed.label() }) catch "";
        txt(ctx, Rect.init(vp.x, vp.y +| 14, vp.w, 26), .caption, path1, .left, th.ink, th.surface);
        var p2buf: [96]u8 = undefined;
        const gain_lbl = if (app.out_ctrl.amp_mode == .desktop) "Desktop \xC2\xB7 High Gain" else "Portable \xC2\xB7 Low/Mid Gain";
        const path2 = std.fmt.bufPrint(&p2buf, "{s}  \xC2\xB7  {s}", .{ app.out_ctrl.route.label(), gain_lbl }) catch "";
        txt(ctx, Rect.init(vp.x, vp.y +| 44, vp.w, 26), .caption, path2, .left, th.muted, th.surface);
    }
}

fn interpSmooth(y0: i32, y1: i32, dx: i32, span: i32) i32 {
    if (span <= 0) return y0;
    const t: i32 = std.math.clamp(@divTrunc(dx * 256, span), 0, 256);
    const t2: i32 = (t * t) >> 8;
    const s: i32 = (t2 * (768 - 2 * t)) >> 8;
    return y0 + @divTrunc((y1 - y0) * s, 256);
}

fn drawEqEditor(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    var pbuf: [32]u8 = undefined;
    var xbuf: [32]u8 = undefined;
    var lbuf: [32]u8 = undefined;
    const p_str = std.fmt.bufPrint(&pbuf, "PRESET: {s}", .{app.dsp_state.preset.label()}) catch "";
    const x_str = std.fmt.bufPrint(&xbuf, "XFEED: {s}", .{app.dsp_state.crossfeed.label()}) catch "";
    const l_str = std.fmt.bufPrint(&lbuf, "R128: {s}", .{app.dsp_state.loudness.label()}) catch "";
    pill(ctx, lo.eq_pills[0], .caption, p_str, false, th.border_strong, th.surface);
    pill(ctx, lo.eq_pills[1], .caption, x_str, app.dsp_state.crossfeed != .off, th.accent, if (app.dsp_state.crossfeed != .off) th.accent_fg else th.bg);
    pill(ctx, lo.eq_pills[2], .caption, l_str, app.dsp_state.loudness != .off, th.accent, if (app.dsp_state.loudness != .off) th.accent_fg else th.bg);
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
            const hz = dap_dsp.eq_band_hz[b];
            const flbl = if (hz >= 1000) (std.fmt.bufPrint(&fbuf, "{d}k", .{hz / 1000}) catch "") else (std.fmt.bufPrint(&fbuf, "{d}", .{hz}) catch "");
            if (selected and lr.w >= 24) {
                ui_gfx.fillRoundedRect(ctx.surf, lr, @min(th.radius_pill, lr.h / 2), th.accent);
                txt(ctx, lr, .caption, flbl, .center, th.accent_fg, th.accent);
            } else {
                txt(ctx, lr, .caption, flbl, .center, th.ink_soft, th.bg);
            }
        }
    }

    // Selected band inspector card + fine steppers + 2x4 quick preset grid
    if (!lo.eq_info_card.isEmpty()) {
        const ic = lo.eq_info_card;
        const g_half: i32 = app.dsp_state.bands_half_db[sel_b];
        const sign: []const u8 = if (g_half > 0) "+" else if (g_half < 0) "-" else " ";
        const abs_h: u32 = @intCast(if (g_half < 0) -g_half else g_half);
        var dbuf: [48]u8 = undefined;
        const dstr = std.fmt.bufPrint(&dbuf, "{d} Hz   {s}{d}.{d} dB", .{ dap_dsp.eq_band_hz[sel_b], sign, abs_h / 2, (abs_h % 2) * 5 }) catch "";
        const pre_abs: u32 = @intCast(@abs(@as(i32, app.dsp_state.preamp_half_db)));
        var prebuf: [40]u8 = undefined;
        const pre_str = std.fmt.bufPrint(&prebuf, "HEADROOM PREAMP: -{d}.{d} dB", .{ pre_abs / 2, (pre_abs % 2) * 5 }) catch "";

        ui_gfx.drawCardElevated(ctx.surf, ic, th.radius_card, th.surface, th.border_strong, th.card_elevation);
        const tw = if (!lo.eq_fine_btns[0].isEmpty()) lo.eq_fine_btns[0].x -| ic.x -| 36 else ic.w -| 32;
        txt(ctx, Rect.init(ic.x +| 20, ic.y +| (if (lo.compact) @as(u16, 12) else 24), tw, 36), if (lo.compact) .body else .heading, dstr, .left, th.ink, th.surface);
        txt(ctx, Rect.init(ic.x +| 20, ic.y +| (if (lo.compact) @as(u16, 46) else 70), tw, 24), .caption, pre_str, .left, th.muted, th.surface);

        pill(ctx, lo.eq_fine_btns[0], .body, "-0.5", false, th.border_strong, th.bg);
        pill(ctx, lo.eq_fine_btns[1], .caption, "0 dB", false, th.muted, th.bg);
        pill(ctx, lo.eq_fine_btns[2], .body, "+0.5", false, th.border_strong, th.bg);
    }

    if (!lo.eq_preset_hdr.isEmpty()) {
        txt(ctx, lo.eq_preset_hdr, .caption, "QUICK PRESETS", .left, th.muted, th.bg);
        const quick_presets = [_]dap_dsp.EqPreset{ .flat, .reference, .bass_boost, .vocal, .classical, .jazz, .rock, .warm_tube };
        for (quick_presets, 0..) |pr, idx| {
            const active = (app.dsp_state.preset == pr);
            pill(ctx, lo.eq_presets[idx], .caption, pr.label(), active, th.accent, if (active) th.accent_fg else th.surface);
        }
    }
}

fn drawOutputAmp(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    txt(ctx, lo.amp_route_hdr, .caption, "OUTPUT ROUTE", .left, th.muted, th.bg);

    const routes = [_]dap_out.OutputRoute{ .se_3_5mm, .bal_4_4mm, .bluetooth, .usb_dac };
    const route_subs = [_][]const u8{
        "Unbalanced",
        "Balanced",
        "LDAC \xC2\xB7 aptX HD",
        "USB Audio",
    };
    const route_icons = [_]ui_gfx.IconKind{ .jack_35, .jack_44, .bluetooth, .sliders };
    for (routes, 0..) |r, idx| {
        const c = lo.amp_routes[idx];
        if (c.isEmpty()) continue;
        const active = (r == app.out_ctrl.route);
        const bg = if (active) th.accent else th.bg;
        const fg = if (active) th.accent_fg else th.ink;
        const sub_c = if (active) Color.blend(th.accent_fg, th.accent, 190) else th.muted;

        ui_gfx.drawCardElevated(ctx.surf, c, th.radius_card, bg, th.border_strong, if (active) th.card_elevation else 1);
        const isz: u16 = if (lo.compact) 26 else 40;
        ui_gfx.drawIcon(ctx.surf, route_icons[idx], c.x +| 16, c.y +| (c.h -| isz) / 2, isz, fg, bg);

        const tx = c.x +| isz +| 28;
        const tw = c.w -| (isz +| 76);
        txt(ctx, Rect.init(tx, c.y +| (if (lo.compact) @as(u16, 10) else 18), tw, 28), if (lo.compact) .caption else .body, r.label(), .left, fg, bg);
        if (c.h >= 60) {
            txt(ctx, Rect.init(tx, c.y +| (if (lo.compact) @as(u16, 36) else 52), tw, 22), .caption, route_subs[idx], .left, sub_c, bg);
        }
        if (active and c.w > 120) {
            const csz: u16 = if (lo.compact) 20 else 32;
            ui_gfx.drawIcon(ctx.surf, .check, c.right() -| csz -| 16, c.y +| (c.h -| csz) / 2, csz, fg, bg);
        } else if (((r == .se_3_5mm and app.out_ctrl.env.se_jack_inserted) or (r == .bal_4_4mm and app.out_ctrl.env.bal_jack_inserted)) and c.w > 220) {
            pill(ctx, Rect.init(c.right() -| 96, c.y +| (c.h -| 28) / 2, 80, 28), .caption, "PLUGGED", false, th.muted, th.surface);
        }
    }

    txt(ctx, lo.amp_mode_hdr, .caption, "AMPLIFIER GAIN", .left, th.muted, th.bg);
    const modes = [_]dap_out.AmpMode{ .portable, .desktop };
    const mode_subs = [_][]const u8{ "Portable \xC2\xB7 Low/Mid Gain", "Desktop \xC2\xB7 High Gain" };
    const desktop_locked = (app.out_ctrl.canEnableDesktop() != .none);
    for (modes, 0..) |m, idx| {
        const c = lo.amp_modes[idx];
        if (c.isEmpty()) continue;
        const active = (m == app.out_ctrl.amp_mode);
        const bg = if (active) th.accent else th.bg;
        const fg = if (active) th.accent_fg else th.ink;
        const sub_c = if (active) Color.blend(th.accent_fg, th.accent, 190) else th.muted;

        ui_gfx.drawCardElevated(ctx.surf, c, th.radius_card, bg, th.border_strong, if (active) th.card_elevation else 1);
        const tw = c.w -| (if (lo.compact) @as(u16, 48) else 116);
        txt(ctx, Rect.init(c.x +| 18, c.y +| (if (lo.compact) @as(u16, 10) else 20), tw, 28), if (lo.compact) .caption else .body, m.label(), .left, fg, bg);
        if (c.h >= 60) {
            txt(ctx, Rect.init(c.x +| 18, c.y +| (if (lo.compact) @as(u16, 36) else 56), tw, 24), .caption, mode_subs[idx], .left, sub_c, bg);
        }
        if (active and c.w > 110) {
            const csz: u16 = if (lo.compact) 20 else 32;
            ui_gfx.drawIcon(ctx.surf, .check, c.right() -| csz -| 16, c.y +| (c.h -| csz) / 2, csz, fg, bg);
        } else if (m == .desktop and desktop_locked and c.w > 220) {
            pill(ctx, Rect.init(c.right() -| 122, c.y +| (c.h -| 30) / 2, 104, 30), .caption, "LOCKED", false, th.danger, th.surface);
        }
    }

    if (!lo.amp_lockout.isEmpty()) {
        const lk = lo.amp_lockout;
        fillAreaTone(ctx, lk, 44);
        ui_gfx.strokeRoundedRect(ctx.surf, lk, th.radius_card, 3, th.danger);
        const pill_w: u16 = if (lo.compact) 96 else 136;
        pill(ctx, Rect.init(lk.x +| 12, lk.y +| (lk.h -| 30) / 2, pill_w, 30), .caption, "INTERLOCK", true, th.danger, th.accent_fg);
        txt(ctx, Rect.init(lk.x +| pill_w +| 24, lk.y +| 4, lk.w -| pill_w -| 36, lk.h -| 8), if (lo.compact) .caption else .body, app.out_ctrl.active_lockout.bannerText(), .left, th.ink, th.surface_alt);
    }

    if (!lo.amp_dac_card.isEmpty()) drawDacFilterCard(app, ctx, lo.amp_dac_card, lo.compact);
    if (!lo.amp_tel_card.isEmpty()) drawOutputTelemetryCard(app, ctx, lo.amp_tel_card, lo.compact);
}

fn drawDacFilterCard(app: *const dap_app.DapApp, ctx: RenderCtx, card: Rect, compact: bool) void {
    const th = ctx.theme;
    const filt = app.dsp_state.dac_filter;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.border_strong, th.card_elevation);
    txt(ctx, Rect.init(card.x +| 18, card.y +| 10, card.w / 2, 24), .caption, "DIGITAL FILTER", .left, th.ink, th.bg);
    if (card.w > 460) {
        pill(ctx, Rect.init(card.right() -| 280, card.y +| 10, 260, 30), .caption, filt.label(), true, th.accent, th.accent_fg);
    } else if (card.w > 260) {
        txt(ctx, Rect.init(card.x +| card.w / 2, card.y +| 10, card.w / 2 -| 18, 24), .caption, filt.label(), .right, th.ink_soft, th.bg);
    }

    const left_pad: u16 = if (compact) 48 else 72;
    const top_pad: u16 = if (compact) 38 else 52;
    const bot_pad: u16 = if (compact) 26 else 36;
    if (card.w <= left_pad + 32 or card.h <= top_pad + bot_pad + 24) return;
    const plot = Rect.init(card.x +| left_pad, card.y +| top_pad, card.w -| left_pad -| 24, card.h -| top_pad -| bot_pad);

    ctx.surf.fillRect(plot, th.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, plot, 4, 1, th.border);
    txt(ctx, Rect.init(card.x +| 6, plot.y +| 2, left_pad -| 12, 18), .caption, "0 dB", .right, th.ink_soft, th.bg);
    txt(ctx, Rect.init(card.x +| 6, plot.y +| plot.h / 2 -| 9, left_pad -| 12, 18), .caption, "-60", .right, th.muted, th.bg);
    txt(ctx, Rect.init(card.x +| 6, plot.bottom() -| 18, left_pad -| 12, 18), .caption, "-120", .right, th.muted, th.bg);

    const nyq_x: u16 = plot.x +| plot.w / 2;
    var dy: u16 = plot.y +| 4;
    while (dy +| 4 < plot.bottom()) : (dy += 8) ctx.surf.vline(nyq_x, dy, 4, th.muted);

    const curve_x = [_]u16{ 0, 38, 44, 48, 51, 54, 58, 66, 80, 100 };
    const curve_a = filt.rolloffAtten();
    var px_arr: [curve_x.len]i32 = undefined;
    var py_arr: [curve_x.len]i32 = undefined;
    for (curve_x, 0..) |cx_p, i| {
        px_arr[i] = @intCast(plot.x +| (@as(u32, plot.w) * cx_p) / 100);
        py_arr[i] = @intCast(plot.y +| (@as(u32, plot.h) * curve_a[i]) / 100);
    }

    const bot_y: i32 = @intCast(plot.bottom() -| 1);
    for (0..curve_x.len - 1) |i| {
        const span = @max(px_arr[i + 1] - px_arr[i], 1);
        var sx: i32 = px_arr[i];
        while (sx < px_arr[i + 1]) : (sx += 2) {
            const cy = interpSmooth(py_arr[i], py_arr[i + 1], sx - px_arr[i], span);
            if (bot_y > cy and sx >= 0) {
                fillAreaTone(ctx, Rect.init(@intCast(sx), @intCast(@max(cy, 0)), 2, @intCast(bot_y - cy)), 76);
            }
        }
        ui_gfx.drawLineAA(ctx.surf, px_arr[i], py_arr[i], px_arr[i + 1], py_arr[i + 1], 3, th.accent, th.surface);
    }

    txt(ctx, Rect.init(plot.x, plot.bottom() +| 4, 72, 20), .caption, "0.0 Fs", .left, th.muted, th.bg);
    txt(ctx, Rect.init(nyq_x -| 64, plot.bottom() +| 4, 128, 20), .caption, "0.50 Fs NYQ", .center, th.ink, th.bg);
    txt(ctx, Rect.init(plot.right() -| 72, plot.bottom() +| 4, 72, 20), .caption, "1.0 Fs", .right, th.muted, th.bg);
}

fn drawTelemetryKvRow(ctx: RenderCtx, x: u16, y: u16, w: u16, label: []const u8, val: []const u8, val_fg: Color) void {
    const th = ctx.theme;
    txt(ctx, Rect.init(x, y, w / 2, 24), .caption, label, .left, th.muted, th.surface);
    txt(ctx, Rect.init(x +| w / 2, y, w -| w / 2, 24), .caption, val, .right, val_fg, th.surface);
}

fn formatDeciSigned(val: ?i16, unit: []const u8, empty: []const u8, buf: []u8) []const u8 {
    const v = val orelse return empty;
    const sign: []const u8 = if (v < 0) "-" else "";
    const a: u32 = @intCast(@abs(@as(i32, v)));
    return std.fmt.bufPrint(buf, "{s}{d}.{d} {s}", .{ sign, a / 10, a % 10, unit }) catch empty;
}

fn drawOutputTelemetryCard(app: *const dap_app.DapApp, ctx: RenderCtx, card: Rect, compact: bool) void {
    const th = ctx.theme;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    const pad: u16 = if (compact) 14 else 24;
    const inner_w = card.w -| (pad * 2);
    txt(ctx, Rect.init(card.x +| pad, card.y +| 12, inner_w / 2, 24), .caption, "OUTPUT & SIGNAL", .left, th.ink, th.surface);

    const is_analog = app.out_ctrl.route.isAnalog();
    const rail_pill = if (!is_analog) "Digital" else if (app.out_ctrl.amp_mode == .desktop) "+/-12V Desktop" else "+/-8.5V Portable";
    if (card.w > 340) pill(ctx, Rect.init(card.right() -| 196, card.y +| 10, 176, 28), .caption, rail_pill, true, th.accent, th.accent_fg);
    ui_gfx.drawRule(ctx.surf, card.x +| pad, card.y +| 44, inner_w, th.border, false);
    const vol = app.dsp_state.volume;
    const vol_pm: u16 = if (vol.muted) 0 else @intCast((@as(u32, @min(vol.step, dap_dsp.VolumeControl.max_step)) * 1000) / dap_dsp.VolumeControl.max_step);
    var vbuf: [16]u8 = undefined;
    drawTelemetryKvRow(ctx, card.x +| pad, card.y +| 54, inner_w, "Volume Attenuation", vol.formatDb(&vbuf), th.ink);
    ui_gfx.drawProgressBar(ctx.surf, Rect.init(card.x +| pad, card.y +| 82, inner_w, 16), vol_pm, th.accent, th.bg, th.border_strong, false);
    const sig = app.out_ctrl.signal;
    var rms_b: [20]u8 = undefined;
    var snr_b: [20]u8 = undefined;
    const rms_s = formatDeciSigned(sig.rms_dbfs_dc, "dBFS", "-- dBFS", &rms_b);
    const snr_s = if (sig.measuredSnrDc()) |s| (std.fmt.bufPrint(&snr_b, "{d}.{d} dB", .{ s / 10, s % 10 }) catch "--.- dB") else "--.- dB";
    var sig_b: [56]u8 = undefined;
    const sig_txt = std.fmt.bufPrint(&sig_b, "{s}  \xC2\xB7  SNR {s}", .{ rms_s, snr_s }) catch "--";
    const clk_s = if (sig.clock_locked) |lk| (if (lk) "PLL Locked" else "Unlocked") else "--";
    var clk_b: [56]u8 = undefined;
    const clk_txt = std.fmt.bufPrint(&clk_b, "{s}  \xC2\xB7  {d} UR / {d} DC", .{ clk_s, sig.underrun_count, sig.dc_fault_count }) catch "--";
    var bt_b: [56]u8 = undefined;
    const route_k: []const u8 = if (app.out_ctrl.route == .bluetooth) "BLE Signal" else "Power Rail";
    const route_v: []const u8 = if (app.out_ctrl.route == .bluetooth) blk: {
        var rb: [16]u8 = undefined;
        var sb: [16]u8 = undefined;
        const r_s = if (sig.bt_rssi_dbm) |r| (std.fmt.bufPrint(&rb, "{d} dBm", .{r}) catch "-- dBm") else "-- dBm";
        const s_s = if (sig.bt_snr_db) |s| (std.fmt.bufPrint(&sb, "{d} dB", .{s}) catch "-- dB") else "-- dB";
        break :blk if (sig.bt_bitrate_kbps) |br|
            (std.fmt.bufPrint(&bt_b, "{s} \xC2\xB7 SNR {s} \xC2\xB7 {d}k", .{ r_s, s_s, br }) catch "--")
        else
            (std.fmt.bufPrint(&bt_b, "{s}  \xC2\xB7  SNR {s}", .{ r_s, s_s }) catch "--");
    } else (if (!is_analog) "Digital Output" else app.out_ctrl.amp_mode.label());
    var pdb: [20]u8 = undefined;
    var tb: [20]u8 = undefined;
    const pd_s = if (app.out_ctrl.env.pd_watts) |watts| (if (watts > 0) (std.fmt.bufPrint(&pdb, "{d}W PD", .{watts}) catch "--") else "Battery") else "--";
    const t_s = formatDeciSigned(app.out_ctrl.env.board_temp_dc, "C", "--.- C", &tb);
    var pt_b: [48]u8 = undefined;
    const pt_txt = std.fmt.bufPrint(&pt_b, "{s}  \xC2\xB7  {s}", .{ pd_s, t_s }) catch "--";
    const rows = [_]struct { k: []const u8, v: []const u8 }{
        .{ .k = "Signal / SNR", .v = sig_txt },
        .{ .k = "Clock / Faults", .v = clk_txt },
        .{ .k = route_k, .v = route_v },
        .{ .k = "Power / Temp", .v = pt_txt },
    };
    const row_step: u16 = if (compact) 28 else 38;
    var ry: u16 = card.y +| (if (compact) @as(u16, 106) else 114);
    for (rows) |row| {
        if (ry +| 24 >= card.bottom()) break;
        drawTelemetryKvRow(ctx, card.x +| pad, ry, inner_w, row.k, row.v, th.ink);
        ry +|= row_step;
    }
    if (app.out_ctrl.active_lockout != .none and ry +| 24 < card.bottom()) {
        drawTelemetryKvRow(ctx, card.x +| pad, ry, inner_w, "Lockout", app.out_ctrl.active_lockout.bannerText(), th.danger);
    }
}

fn drawRecorder(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const attached = app.recorder.backend_attached;
    if (!lo.rec_status_card.isEmpty()) {
        const sc = lo.rec_status_card;
        ui_gfx.drawCardElevated(ctx.surf, sc, th.radius_card, th.surface, th.border_strong, th.card_elevation);
        txt(ctx, Rect.init(sc.x +| 20, sc.y +| 14, sc.w -| 210, 32), if (lo.compact) .body else .heading, app.recorder.source.label(), .left, th.ink, th.surface);
        const state_txt = if (!attached) "UNAVAILABLE" else switch (app.recorder.state) {
            .idle => "IDLE",
            .recording => "RECORDING",
            .paused => "PAUSED",
            .saved => "SAVED",
        };
        const is_rec = attached and (app.recorder.state == .recording);
        pill(ctx, Rect.init(sc.x +| 20, sc.y +| (sc.h -| 50), 172, 36), .caption, state_txt, is_rec, if (is_rec) th.danger else th.border_strong, if (is_rec) th.accent_fg else th.bg);
        if (sc.w > 300) {
            var ebuf: [16]u8 = undefined;
            txt(ctx, Rect.init(sc.right() -| 190, sc.y +| 12, 170, 42), if (lo.compact) .body else .display, if (attached) formatMmSs(app.recorder.elapsed_ms, &ebuf) else "--:--", .right, if (attached) th.ink else th.muted, th.surface);
            var fbuf: [48]u8 = undefined;
            const status_sub = if (!attached) "Mic input not attached" else (std.fmt.bufPrint(&fbuf, "WAV 48kHz/24-bit  \xC2\xB7  GAIN +{d} dB", .{app.recorder.gain_db}) catch "");
            txt(ctx, Rect.init(sc.x +| 200, sc.y +| (sc.h -| 42), sc.w -| 220, 24), .caption, status_sub, .right, th.muted, th.surface);
        }
    }
    if (!lo.rec_vu_card.isEmpty()) {
        const vc = lo.rec_vu_card;
        ui_gfx.drawCardElevated(ctx.surf, vc, th.radius_card, th.bg, th.border_strong, th.card_elevation);
        txt(ctx, Rect.init(vc.x +| 20, vc.y +| 14, vc.w / 2, 24), .caption, "INPUT PEAK LEVEL (DBFS)", .left, th.muted, th.bg);
        var pkbuf: [24]u8 = undefined;
        var pm: u16 = 0;
        var pk_s: []const u8 = "-- dBFS";
        const has_pk = attached and app.recorder.peak_dbfs_tenths != null;
        if (has_pk) {
            const clamped: i32 = std.math.clamp(app.recorder.peak_dbfs_tenths.?, -960, 0);
            pm = @intCast((@as(u32, @intCast(clamped + 960)) * 1000) / 960);
            const pk_abs: u32 = @intCast(@abs(clamped));
            pk_s = std.fmt.bufPrint(&pkbuf, "-{d}.{d} dBFS", .{ pk_abs / 10, pk_abs % 10 }) catch "-- dBFS";
        }
        txt(ctx, Rect.init(vc.right() -| 190, vc.y +| 12, 170, 28), .body, pk_s, .right, if (has_pk) th.ink else th.muted, th.bg);
        const meter_r = Rect.init(vc.x +| 20, vc.y +| 54, vc.w -| 40, if (lo.compact) 30 else 42);
        fillAreaTone(ctx, meter_r, 32);
        ui_gfx.drawProgressBar(ctx.surf, meter_r, pm, th.accent, th.surface_alt, th.border_strong, false);
        const db_marks = [_][]const u8{ "-96", "-60", "-36", "-18", "-6", "0 dB" };
        for (db_marks, 0..) |mk, mi| {
            const mx = meter_r.x +| @as(u16, @intCast((@as(u32, meter_r.w -| 44) * mi) / 5));
            txt(ctx, Rect.init(mx, meter_r.bottom() +| 8, 44, 20), .caption, mk, if (mi == 0) .left else if (mi == 5) .right else .center, th.muted, th.bg);
        }
    }
    if (!lo.rec_btns[0].isEmpty()) {
        const is_rec = attached and (app.recorder.state == .recording);
        const br: FontRole = if (lo.compact) .caption else .body;
        const btn_fg = if (attached) th.border_strong else th.border;
        pill(ctx, lo.rec_btns[0], br, if (is_rec) "PAUSE" else "RECORD", is_rec, if (is_rec) th.accent else btn_fg, if (is_rec) th.accent_fg else th.bg);
        pill(ctx, lo.rec_btns[1], br, "STOP & SAVE", false, btn_fg, th.surface);
        pill(ctx, lo.rec_btns[2], .caption, if (app.recorder.source == .mems_im73a135) "SRC: MEMS" else "SRC: TRRS", false, th.muted, th.bg);
    }
    if (!lo.rec_footer.isEmpty()) {
        var cbuf: [64]u8 = undefined;
        const foot_s = if (!attached) "Mic input not attached" else (std.fmt.bufPrint(&cbuf, "Saved Clips: {d}  \xC2\xB7  High-Pass Filter {s}", .{
            app.recorder.saved_clips, if (app.recorder.hpf_enabled) "On" else "Off",
        }) catch "");
        txt(ctx, lo.rec_footer, .caption, foot_s, .center, th.muted, th.bg);
    }
}

fn drawBottomNav(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    ctx.surf.fillRect(lo.nav_bar, th.bg);
    ctx.surf.fillRect(Rect.init(lo.nav_bar.x, lo.nav_bar.y, lo.nav_bar.w, 2), th.border_strong);
    const labels = [_][]const u8{ "LIB", "PLAY", "EQ", "AMP", "REC" };
    const icons = [_]ui_gfx.IconKind{ .toc, .vinyl, .sliders, if (app.out_ctrl.route == .bal_4_4mm) .jack_44 else .jack_35, .music };
    const isz: u16 = if (lo.compact) 20 else 24;
    for (labels, 0..) |lbl, i| {
        const slot = lo.nav_tabs[i];
        if (slot.isEmpty()) continue;
        const active = (@backingInt(app.screen) == i);
        if (active and slot.w > 16) {
            const box = slot.insetXY(if (lo.compact) 4 else 8, if (lo.compact) 5 else 8);
            ui_gfx.fillRoundedRect(ctx.surf, box, @min(th.radius_card, 12), th.accent);
            if (slot.w >= 40) ui_gfx.drawIcon(ctx.surf, icons[i], box.x +| (box.w -| isz) / 2, box.y +| 5, isz, th.accent_fg, th.accent);
            txt(ctx, Rect.init(box.x, box.y +| isz +| 8, box.w, box.h -| isz -| 10), .caption, lbl, .center, th.accent_fg, th.accent);
        } else {
            if (i > 0) ctx.surf.vline(slot.x, slot.y +| 14, slot.h -| 28, th.border);
            if (slot.w >= 40) ui_gfx.drawIcon(ctx.surf, icons[i], slot.x +| (slot.w -| isz) / 2, slot.y +| (if (lo.compact) @as(u16, 10) else 14), isz, th.ink_soft, th.bg);
            txt(ctx, Rect.init(slot.x +| 2, slot.y +| (if (lo.compact) @as(u16, 34) else 42), slot.w -| 4, 22), .caption, lbl, .center, th.muted, th.bg);
        }
    }
}

fn drawTrackModal(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const tr = app.modalTrack();
    if (app.track_modal == .action_sheet) {
        if (lo.track_sheet_card.isEmpty()) return;
        ui_gfx.drawCardElevated(ctx.surf, lo.track_sheet_card, th.radius_card, th.bg, th.border_strong, 3);
        ui_gfx.strokeRoundedRect(ctx.surf, lo.track_sheet_card, th.radius_card, 3, th.border_strong);
        txt(ctx, lo.track_sheet_title, .body, if (tr) |t| t.title() else "Track Actions", .center, th.ink, th.bg);
        var sbuf: [96]u8 = undefined;
        const sub = if (tr) |t| (std.fmt.bufPrint(&sbuf, "{s} \xC2\xB7 {s}", .{ t.artist(), t.album() }) catch t.artist()) else "";
        txt(ctx, lo.track_sheet_subtitle, .caption, sub, .center, th.muted, th.bg);
        const labels = [4][]const u8{ "Play Now", "Play Next", "Add to Queue", "Track Info" };
        for (lo.track_sheet_btns, 0..) |br, i| pill(ctx, br, .body, labels[i], i == 0, th.accent, if (i == 0) th.accent_fg else th.surface);
        pill(ctx, lo.track_sheet_cancel, .body, "Cancel", false, th.border_strong, th.bg);
        return;
    }
    if (lo.track_info_card.isEmpty()) return;
    ui_gfx.drawCardElevated(ctx.surf, lo.track_info_card, th.radius_card, th.bg, th.border_strong, 3);
    ui_gfx.strokeRoundedRect(ctx.surf, lo.track_info_card, th.radius_card, 3, th.border_strong);
    txt(ctx, lo.track_info_title, .heading, "Track Info", .center, th.ink, th.bg);
    if (tr) |t| {
        var bbuf: [44]u8 = undefined;
        var dbuf: [20]u8 = undefined;
        var abuf: [96]u8 = undefined;
        const art_alb = std.fmt.bufPrint(&abuf, "{s} \xC2\xB7 {s}", .{ t.artist(), t.album() }) catch t.artist();
        const rows = [5][]const u8{ t.title(), art_alb, formatHiResBadge(t, &bbuf), formatMmSs(t.duration_ms, &dbuf), t.folder() };
        for (lo.track_info_rows, 0..) |rr, i| txt(ctx, rr, .caption, rows[i], .left, if (i == 0) th.ink else th.muted, th.bg);
    }
    pill(ctx, lo.track_info_close, .body, "Close", true, th.accent, th.accent_fg);
}

test "dap renderer draws all 5 screens cleanly on gray4 (epaper_light, epaper_dark) across full and compact viewports with zero OOB" {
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
        .{ .w = 1072, .h = 1344, .fmt = .gray4, .th = ui_gfx.Theme.epaper_dark },
        .{ .w = 480, .h = 760, .fmt = .gray4, .th = ui_gfx.Theme.epaper_dark },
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

        dap.handleAction(.{ .open_screen = .recorder });
        _ = draw(&dap, ctx);
        const crc_rec_unattached = surf.crc32();

        dap.recorder.attachBackend(true);
        dap.handleAction(.recorder_start);
        dap.feedRecorderPeak(1000, -140);
        _ = draw(&dap, ctx);
        const crc_rec = surf.crc32();

        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        try std.testing.expect(crc_lib != crc_play);
        try std.testing.expect(crc_play != crc_eq);
        try std.testing.expect(crc_eq != crc_out);
        try std.testing.expect(crc_out != crc_rec);
        try std.testing.expect(crc_rec_unattached != crc_rec);
    }
}

test "dap renderer handles empty library, browse tab filtering, null telemetry, and narrow canvases safely" {
    var dap = dap_app.DapApp.init();
    var buf: [(1072 * 1344) / 2]u8 = undefined;
    var surf = Surface.init(1072, 1344, &buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    // Empty library renders honest empty state without OOB.
    _ = draw(&dap, ctx);
    const crc_empty = surf.crc32();
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

    // Adding a music track updates Artists/Tracks views while Audiobooks stays empty.
    try dap.lib.addTrack(.{ .id = 1, .title = "Short", .artist = "Artist", .album = "Album", .duration_ms = 1000, .has_cover_art = true });
    _ = draw(&dap, ctx);
    const crc_artists = surf.crc32();
    try std.testing.expect(crc_artists != crc_empty);
    dap.handleAction(.{ .select_browse_tab = .audiobooks });
    _ = draw(&dap, ctx);
    const crc_ab_empty = surf.crc32();
    try std.testing.expect(crc_ab_empty != crc_artists);

    // Narrow canvas & extreme values safety.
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

test "dap renderer epaper_dark preserves dark background and high foreground contrast on all 5 tabs" {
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
    const dark_buf = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(dark_buf);

    const screens = [_]dap_app.Screen{ .library, .now_playing, .eq_editor, .output_amp, .recorder };
    for (screens) |scr| {
        dap.screen = scr;
        var s_light = Surface.init(w, h, light_buf, .gray4);
        var s_dark = Surface.init(w, h, dark_buf, .gray4);
        _ = draw(&dap, .{ .surf = &s_light, .theme = &ui_gfx.Theme.epaper_light });
        _ = draw(&dap, .{ .surf = &s_dark, .theme = &ui_gfx.Theme.epaper_dark });
        try std.testing.expectEqual(@as(u32, 0), s_dark.oob_writes);
        try std.testing.expect(s_dark.crc32() != s_light.crc32());

        var dark_px: usize = 0;
        var bright_px: usize = 0;
        for (dark_buf) |byte| {
            const hi: u4 = @truncate(byte >> 4);
            const lo: u4 = @truncate(byte & 0x0F);
            if (hi <= 3) dark_px += 1;
            if (lo <= 3) dark_px += 1;
            if (hi >= 12) bright_px += 1;
            if (lo >= 12) bright_px += 1;
        }
        const total_px: usize = @as(usize, w) * @as(usize, h);
        // Majority of pixels on epaper_dark must be genuinely dark (no hardcoded light fills).
        try std.testing.expect(dark_px * 2 > total_px);
        // Crisp light text/icons/borders must be present for readability on every tab.
        try std.testing.expect(bright_px > 2000);
    }
}
