//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Renders DAP interactive sheets and cover-art / audiobook / search widgets:
//! - Floyd-Steinberg `gray4` album cover art blitter for `drawVinylSleeve` (RA8FW-2362)
//! - Audiobook `-15s`, `+30s`, Speed (`0.75x..2.0x`), and Bookmark strip (RA8FW-2363)
//! - Library Search keyboard overlay, Up-Next Queue editor, Playlist editor,
//!   and Bookmarks sheet (RA8FW-2364).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dap_app = @import("app.zig");
const dap_layout = @import("layout.zig");
const dap_render = @import("render.zig");
const sheets = @import("sheets.zig");

const Color = ui_gfx.Color;
const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;

const txt = dap_render.txt;
const pill = dap_render.pill;

/// Blits packed 4-bit Floyd-Steinberg dithered album art centered inside `inner`.
pub noinline fn blitCoverArtGray4(app: *const dap_app.DapApp, ctx: RenderCtx, inner: Rect) bool {
    const cov = app.cover_art;
    const pix = cov.pixels_gray4 orelse return false;
    if (!cov.available or cov.width_px == 0 or cov.height_px == 0 or inner.w < 16 or inner.h < 16) return false;
    const stride: usize = if (cov.stride_bytes > 0) cov.stride_bytes else (@as(usize, cov.width_px) + 1) / 2;
    if (stride * cov.height_px > pix.len) return false;

    const pad: u16 = 4;
    const box = inner.inset(pad);
    if (box.w < 8 or box.h < 8) return false;

    // Aspect-preserving fit inside `box`.
    var dst_w: u16 = box.w;
    var dst_h: u16 = box.h;
    if (@as(u32, cov.width_px) * box.h >= @as(u32, cov.height_px) * box.w) {
        dst_h = @intCast(@max((@as(u32, cov.height_px) * dst_w) / cov.width_px, 1));
    } else {
        dst_w = @intCast(@max((@as(u32, cov.width_px) * dst_h) / cov.height_px, 1));
    }
    const ox: u16 = box.x +| (box.w -| dst_w) / 2;
    const oy: u16 = box.y +| (box.h -| dst_h) / 2;

    var dy: u16 = 0;
    while (dy < dst_h) : (dy += 1) {
        const sy: usize = (@as(usize, dy) * cov.height_px) / dst_h;
        const row_off = sy * stride;
        var dx: u16 = 0;
        while (dx < dst_w) : (dx += 1) {
            const sx: usize = (@as(usize, dx) * cov.width_px) / dst_w;
            const byte = pix[row_off + (sx >> 1)];
            const g4: u4 = if ((sx & 1) == 0) @truncate(byte >> 4) else @truncate(byte & 0x0F);
            ctx.surf.setPixel(ox + dx, oy + dy, Color.fromGray4(g4));
        }
    }
    ui_gfx.strokeRoundedRect(ctx.surf, Rect.init(ox, oy, dst_w, dst_h), 0, 1, ctx.theme.border_strong);
    return true;
}

/// Draws Now Playing heart (favorite) button and audiobook `-15s / +30s / Speed / +BM` pills.
pub noinline fn drawNowPlayingExtras(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const tr_opt = app.currentTrack();
    if (!lo.np_fav_btn.isEmpty() and tr_opt != null) {
        const fav = tr_opt.?.is_favorite;
        pill(ctx, lo.np_fav_btn, .caption, if (fav) "* FAV" else "FAV", fav, th.accent, if (fav) th.accent_fg else th.bg);
    }
    if (tr_opt != null and tr_opt.?.is_audiobook) {
        if (!lo.np_ab_back15.isEmpty()) {
            pill(ctx, lo.np_ab_back15, .caption, "-15s", false, th.border_strong, th.bg);
        }
        if (!lo.np_ab_fwd30.isEmpty()) {
            pill(ctx, lo.np_ab_fwd30, .caption, "+30s", false, th.border_strong, th.bg);
        }
        if (!lo.np_ab_speed.isEmpty()) {
            var sbuf: [12]u8 = undefined;
            const slbl = sheets.formatSpeedLabel(app.playback_speed_pct, &sbuf);
            pill(ctx, lo.np_ab_speed, .caption, slbl, app.playback_speed_pct != 100, th.accent, if (app.playback_speed_pct != 100) th.accent_fg else th.bg);
        }
        if (!lo.np_ab_bm.isEmpty()) {
            pill(ctx, lo.np_ab_bm, .caption, "+BM", false, th.border_strong, th.bg);
        }
    }
}

pub noinline fn drawOverlaySheet(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    switch (app.sheets.active) {
        .none => {},
        .search_keyboard => app.sheets.keyboard.draw(ctx, app.sheets.keyboard.bounds),
        .up_next_queue => drawUpNextSheet(app, ctx, lo),
        .playlist_editor => drawPlaylistEditorSheet(app, ctx, lo),
        .bookmarks => drawBookmarksSheet(app, ctx, lo),
    }
}

noinline fn drawUpNextSheet(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const card = lo.sheet_card;
    if (card.isEmpty()) return;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.border_strong, 3);
    txt(ctx, lo.sheet_title, .heading, "UP NEXT QUEUE", .left, th.ink, th.bg);
    pill(ctx, lo.sheet_close_btn, .caption, "Close", false, th.border_strong, th.bg);
    pill(ctx, lo.sheet_action_a, .caption, "Save M3U", true, th.accent, th.accent_fg);
    pill(ctx, lo.sheet_action_b, .caption, "Clear", false, th.border_strong, th.bg);

    const start = @min(app.sheets.queue_scroll, app.queue_len);
    for (0..6) |vis| {
        const r = lo.sheetRowRect(vis);
        if (r.isEmpty()) break;
        const qi = start + vis;
        if (qi >= app.queue_len) break;
        const is_cur = (qi == app.queue_index);
        const bg = if (is_cur) th.surface else th.bg;
        ui_gfx.drawCardElevated(ctx.surf, r, 6, bg, if (is_cur) th.border_strong else th.border, 1);
        const tid = app.queue[qi];
        const title_s = if (app.lib.findTrack(tid)) |tr| tr.title() else "Track";
        const text_w = r.w -| 156;
        txt(ctx, Rect.init(r.x +| 12, r.y +| 4, text_w, r.h -| 8), .body, title_s, .left, th.ink, bg);
        pill(ctx, lo.sheetRowUpBtn(vis), .caption, "^", false, th.border_strong, bg);
        pill(ctx, lo.sheetRowDownBtn(vis), .caption, "v", false, th.border_strong, bg);
        pill(ctx, lo.sheetRowRemoveBtn(vis), .caption, "X", false, th.border_strong, bg);
    }
}

noinline fn drawPlaylistEditorSheet(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const card = lo.sheet_card;
    if (card.isEmpty()) return;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.border_strong, 3);
    const pl_opt = app.lib.findPlaylist(app.sheets.selected_playlist_id);
    const hdr = if (pl_opt) |pl| pl.name() else "PLAYLIST EDITOR";
    txt(ctx, lo.sheet_title, .heading, hdr, .left, th.ink, th.bg);
    pill(ctx, lo.sheet_close_btn, .caption, "Close", false, th.border_strong, th.bg);
    pill(ctx, lo.sheet_action_a, .caption, "+ Add Cur", true, th.accent, th.accent_fg);
    pill(ctx, lo.sheet_action_b, .caption, "Play All", false, th.border_strong, th.bg);

    if (pl_opt) |pl| {
        const start = @min(app.sheets.playlist_scroll, pl.track_count);
        for (0..6) |vis| {
            const r = lo.sheetRowRect(vis);
            if (r.isEmpty()) break;
            const idx = start + vis;
            if (idx >= pl.track_count) break;
            ui_gfx.drawCardElevated(ctx.surf, r, 6, th.bg, th.border, 1);
            const title_s = if (app.lib.findTrack(pl.track_ids[idx])) |tr| tr.title() else "Track";
            txt(ctx, Rect.init(r.x +| 12, r.y +| 4, r.w -| 110, r.h -| 8), .body, title_s, .left, th.ink, th.bg);
            pill(ctx, lo.sheetRowRemoveBtn(vis), .caption, "X", false, th.border_strong, th.bg);
        }
    }
}

noinline fn drawBookmarksSheet(app: *const dap_app.DapApp, ctx: RenderCtx, lo: *const dap_layout.Layout) void {
    const th = ctx.theme;
    const card = lo.sheet_card;
    if (card.isEmpty()) return;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.border_strong, 3);
    txt(ctx, lo.sheet_title, .heading, "BOOKMARKS", .left, th.ink, th.bg);
    pill(ctx, lo.sheet_close_btn, .caption, "Close", false, th.border_strong, th.bg);
    pill(ctx, lo.sheet_action_a, .caption, "+ Mark Now", true, th.accent, th.accent_fg);
    pill(ctx, lo.sheet_action_b, .caption, "Reset", false, th.border_strong, th.bg);

    const tid = if (app.currentTrack()) |tr| tr.id else 0;
    var list: [16]board_bm.ManualBookmark = undefined;
    const n = app.sheets.bookmarks.collectManualsForTrack(tid, &list);
    for (0..6) |vis| {
        const r = lo.sheetRowRect(vis);
        if (r.isEmpty() or vis >= n) break;
        ui_gfx.drawCardElevated(ctx.surf, r, 6, th.bg, th.border, 1);
        var tbuf: [16]u8 = undefined;
        const ts = dap_render.formatMmSs(list[vis].position_ms, &tbuf);
        txt(ctx, Rect.init(r.x +| 12, r.y +| 4, 120, r.h -| 8), .body, ts, .left, th.ink, th.bg);
        txt(ctx, Rect.init(r.x +| 136, r.y +| 4, r.w -| 220, r.h -| 8), .caption, list[vis].label(), .left, th.muted, th.bg);
        pill(ctx, lo.sheetRowRemoveBtn(vis), .caption, "X", false, th.border_strong, th.bg);
    }
}

const board_bm = @import("board").audio_bookmarks;
