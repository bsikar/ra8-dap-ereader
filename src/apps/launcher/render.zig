//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Stage 5 concrete display-agnostic renderer for the Home Launcher (`ui_gfx`).
//! Zero `anytype`, zero raw `u4` colors, zero hardcoded font sizes or radii:
//! consumes `ui_gfx.RenderCtx`, semantic `Theme` tokens, baked 4-bit AA
//! Liberation 2 fonts, and single-source-of-truth rects from `layout.zig`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const interaction = @import("interaction.zig");
const shade_render = @import("shade_render.zig");
const layout = @import("layout.zig");
const launcher_app = @import("app.zig");
const recent = @import("recent.zig");
const registry = @import("registry.zig");
const status_bar = @import("status_bar.zig");
const oobe = @import("oobe.zig");

const Color = ui_gfx.Color;
const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;

pub const RenderStats = struct {
    shade_open: bool,
    core_cards_drawn: usize = 0,
    fwapp_tiles_drawn: usize = 0,
};
/// Draws the entire Home Launcher (2x2 core cards, hero book or `.fwapp` strip,
/// Recent Activity feed, Now Playing mini-bar, and optional QuickShade overlay).
pub fn draw(app: *const launcher_app.LauncherApp, ctx: RenderCtx) RenderStats {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    ctx.surf.clear(ctx.theme.bg);
    if (w == 0 or h == 0) {
        return .{ .shade_open = app.shade.open };
    }
    if (app.oobe.active) {
        oobe.draw(&app.oobe, ctx);
        return .{ .shade_open = false };
    }
    const lo = layout.Layout.compute(w, h, ctx.theme.pad_screen);
    const latest_book = findLatestActivity(app, .book_read);
    const latest_photo = findLatestActivity(app, .photo_capture);
    // 1. 2x2 Tactile Core App Cards (only draw heavy HW focus ring when navigating via physical keys)
    var core_drawn: usize = 0;
    for (app.reg.entries[0..@min(app.reg.count, 4)], 0..) |*entry, i| {
        const sel = app.nav_focus_visible and (i == app.reg.selected_index);
        drawCoreAppCard(app, ctx, lo.core_cards[i], lo.compact, entry, sel, latest_book, latest_photo);
        core_drawn += 1;
    }
    // 2. Middle Editorial Section: discovered `.fwapp` strip OR "Currently Reading" hero card
    var fwapp_total: usize = 0;
    for (app.reg.entries[0..app.reg.count]) |*entry| {
        if (entry.kind == .third_party_fwapp) fwapp_total += 1;
    }
    var fwapp_drawn: usize = 0;
    if (fwapp_total > 0) {
        fwapp_drawn = drawFwappSection(app, ctx, &lo, fwapp_total);
        if (!lo.hero_card_compact.isEmpty()) {
            drawCurrentlyReadingCompact(ctx, lo.hero_card_compact, lo.compact, latest_book);
        }
    } else {
        drawCurrentlyReadingHero(ctx, &lo, latest_book);
    }
    // 2b. Appended 5th Files tile (sits below middle section without moving 2x2 cards)
    if (!lo.files_card.isEmpty()) {
        if (app.reg.findIndex("files")) |fidx| {
            const entry = &app.reg.entries[fidx];
            drawFilesAppCard(ctx, lo.files_card, lo.compact, entry, app.nav_focus_visible and fidx == app.reg.selected_index);
            core_drawn += 1;
        }
    }
    // 3. Recent Activity Feed
    drawRecentActivity(app, ctx, &lo);
    // 4. Bottom Audio Status / Now Playing Mini-Bar (driven strictly by live_audio)
    if (!lo.mini_bar.isEmpty()) {
        drawNowPlayingMiniBar(app, ctx, lo.mini_bar, lo.mini_bar_play_pause, lo.compact);
    }
    // 5. Pull-down Quick Controls Shade + persistent global mic status banner
    if (app.shade.open) {
        drawQuickShade(app, ctx, &lo);
        return .{
            .shade_open = true,
            .core_cards_drawn = core_drawn,
            .fwapp_tiles_drawn = fwapp_drawn,
        };
    }
    _ = drawGlobalMicBannerOverlay(app, ctx);
    return .{
        .shade_open = false,
        .core_cards_drawn = core_drawn,
        .fwapp_tiles_drawn = fwapp_drawn,
    };
}
/// Renders ONLY the QuickShade system overlay over an already-rendered active app surface
/// without clearing the underlying app content. Returns true when the shade was open and drawn.
pub fn drawGlobalMicBannerOverlay(app: *const launcher_app.LauncherApp, ctx: RenderCtx) bool {
    return status_bar.drawGlobalMicBanner(.{
        .mic_active = app.shade.mic_active,
        .mic_muted = app.shade.mic_muted,
    }, ctx);
}

pub fn drawQuickShadeOverlay(app: *const launcher_app.LauncherApp, ctx: RenderCtx) bool {
    if (!app.shade.open) return drawGlobalMicBannerOverlay(app, ctx);
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w == 0 or h == 0) return false;
    const lo = layout.Layout.compute(w, h, ctx.theme.pad_screen);
    drawQuickShade(app, ctx, &lo);
    return true;
}

noinline fn drawCurrentlyReadingCompact(
    ctx: RenderCtx,
    card: Rect,
    compact: bool,
    latest_book: ?*const recent.RecentItem,
) void {
    const th = ctx.theme;
    const has_book = latest_book != null;
    ui_gfx.drawCardElevated(
        ctx.surf,
        card,
        th.radius_card,
        th.bg,
        if (has_book) th.border_strong else th.border,
        if (has_book) th.card_elevation else 1,
    );
    const inner = card.insetXY(if (compact) 12 else 20, if (compact) 8 else 14);
    if (inner.isEmpty()) return;
    var cur = inner;
    const badge_sz: u16 = @min(if (compact) @as(u16, 40) else 56, inner.h);
    if (cur.w > badge_sz + 32) {
        const bs = cur.splitLeft(badge_sz);
        const badge = Rect.init(bs.left.x, bs.left.y +| (bs.left.h -| badge_sz) / 2, badge_sz, badge_sz);
        fillSoftBadge(ctx, badge, @min(th.radius_card, badge_sz / 4));
        const isz: u16 = @min(if (compact) @as(u16, 22) else 30, badge_sz -| 10);
        ui_gfx.drawIcon(ctx.surf, .book, badge.x +| (badge.w -| isz) / 2, badge.y +| (badge.h -| isz) / 2, isz, th.ink, th.surface_alt);
        cur = bs.rest.splitLeft(if (compact) 10 else 16).rest;
    }
    const pill_w: u16 = @min(if (compact) @as(u16, 108) else 156, cur.w / 3);
    if (cur.w > pill_w + 64) {
        const ps = cur.splitRight(pill_w);
        const pill_h: u16 = @min(if (compact) @as(u16, 30) else 40, ps.right.h);
        const pill = Rect.init(ps.right.x, ps.right.y +| (ps.right.h -| pill_h) / 2, ps.right.w, pill_h);
        drawThemedPill(ctx, pill, ctx.font(.caption), if (has_book) "Resume" else "E-Reader", has_book, th.bg);
        cur = ps.rest.splitRight(10).rest;
    }
    const s1 = cur.splitTop(if (compact) 18 else 22);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), s1.top, "CURRENTLY READING", .left, th.muted, th.bg);
    const s2 = s1.rest.splitTop(if (compact) 24 else 36);
    if (latest_book) |book| {
        ui_gfx.drawTextAligned(ctx.surf, if (compact) ctx.font(.body) else ctx.font(.heading), s2.top, book.label(), .left, th.ink, th.bg);
        if (!s2.rest.isEmpty() and book.subtitle().len > 0) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), s2.rest, book.subtitle(), .left, th.muted, th.bg);
        }
    } else {
        ui_gfx.drawTextAligned(ctx.surf, if (compact) ctx.font(.body) else ctx.font(.heading), s2.top, "No active book", .left, th.ink, th.bg);
        if (!s2.rest.isEmpty()) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), s2.rest, "Tap to browse library", .left, th.muted, th.bg);
        }
    }
}

noinline fn drawCoreAppCard(
    app: *const launcher_app.LauncherApp,
    ctx: RenderCtx,
    card: Rect,
    compact: bool,
    entry: *const registry.AppEntry,
    sel: bool,
    latest_book: ?*const recent.RecentItem,
    latest_photo: ?*const recent.RecentItem,
) void {
    if (card.isEmpty()) return;
    const th = ctx.theme;
    const card_bg = if (sel) th.surface else th.bg;
    const card_border = if (sel) th.border_strong else th.border;
    const elev: u8 = if (sel) @min(th.card_elevation +| 1, 3) else if (th.card_elevation > 0) 1 else 0;
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, card_bg, card_border, elev);
    const pad_x: u16 = if (compact) 14 else 28;
    const pad_y: u16 = if (compact) 10 else 22;
    // Tactile vertical accent stripe aligned cleanly to icon/subtitle vertical padding
    if (sel and card.h > pad_y * 2 + 12) {
        ui_gfx.fillRoundedRect(ctx.surf, Rect.init(card.x +| 6, card.y +| pad_y, 4, card.h -| (pad_y * 2)), 2, th.accent);
    }
    const inner = card.insetXY(pad_x, pad_y);
    if (inner.isEmpty()) return;
    // Top row: sculpted icon medallion + editorial category kicker & chevron
    const med_sz: u16 = if (compact) 36 else 64;
    const icon_sz: u16 = if (compact) 20 else 32;
    const top_row = inner.splitTop(med_sz);
    const icon_kind: ui_gfx.IconKind = switch (entry.icon) {
        .reader => .book,
        .music => .music,
        .camera => .camera,
        .settings => .settings,
        .folder => .folder,
        else => .info,
    };
    if (inner.w >= med_sz) {
        const med = top_row.top.splitLeft(med_sz).left;
        const med_r = @min(th.radius_card, med_sz / 4);
        const ix = med.x +| (med.w -| icon_sz) / 2;
        const iy = med.y +| (med.h -| icon_sz) / 2;
        if (sel) {
            ui_gfx.fillRoundedRect(ctx.surf, med, med_r, th.accent);
            ui_gfx.drawIcon(ctx.surf, icon_kind, ix, iy, icon_sz, th.accent_fg, th.accent);
        } else {
            fillSoftBadge(ctx, med, med_r);
            ui_gfx.drawIcon(ctx.surf, icon_kind, ix, iy, icon_sz, th.ink, th.surface_alt);
        }
    }
    if (inner.w > med_sz + 32) {
        const right_top = top_row.top.splitLeft(med_sz +| 10).rest;
        const chev_sz: u16 = if (compact) 12 else 16;
        const chev_s = right_top.splitRight(chev_sz +| 4);
        ui_gfx.drawChevron(
            ctx.surf,
            chev_s.right.x +| 4,
            chev_s.right.y +| (chev_s.right.h -| chev_sz) / 2,
            chev_sz,
            .right,
            if (sel) th.ink else th.muted,
            card_bg,
        );
    }
    // Proportional heading + live hardware/state subtitle
    const below = top_row.rest.splitTop(if (compact) 4 else 14).rest;
    const title_font = if (compact) ctx.font(.body) else ctx.font(.heading);
    const sub_font = if (compact) ctx.font(.caption) else ctx.font(.body);
    const title_h = @min(ui_gfx.lineHeight(title_font) +| 4, below.h);
    const t_split = below.splitTop(title_h);
    ui_gfx.drawTextAligned(ctx.surf, title_font, t_split.top, entry.title(), .left, th.ink, card_bg);
    const sub_r = t_split.rest.splitTop(if (compact) 2 else 6).rest;
    if (!sub_r.isEmpty()) {
        var sub_buf: [64]u8 = undefined;
        const sub = formatCoreSubtitle(app, entry.icon, latest_book, latest_photo, &sub_buf);
        ui_gfx.drawTextAligned(ctx.surf, sub_font, sub_r, sub, .left, th.muted, card_bg);
    }
}

fn drawFilesAppCard(
    ctx: RenderCtx,
    card: Rect,
    compact: bool,
    entry: *const registry.AppEntry,
    sel: bool,
) void {
    if (card.isEmpty()) return;
    const th = ctx.theme;
    const card_bg = if (sel) th.surface else th.bg;
    const card_border = if (sel) th.border_strong else th.border;
    const elev: u8 = if (sel) @min(th.card_elevation +| 1, 3) else if (th.card_elevation > 0) 1 else 0;
    ui_gfx.drawCardElevated(ctx.surf, card, @min(th.radius_card, 14), card_bg, card_border, elev);
    const inner = card.insetXY(if (compact) 12 else 20, if (compact) 5 else 8);
    if (inner.isEmpty()) return;
    var cur = inner;
    const badge_sz: u16 = @min(if (compact) @as(u16, 28) else 38, inner.h);
    if (cur.w >= badge_sz + 8) {
        const bs = cur.splitLeft(badge_sz);
        const badge = Rect.init(bs.left.x, bs.left.y +| (bs.left.h -| badge_sz) / 2, badge_sz, badge_sz);
        const isz: u16 = @min(if (compact) @as(u16, 16) else 22, badge_sz -| 8);
        const ix = badge.x +| (badge.w -| isz) / 2;
        const iy = badge.y +| (badge.h -| isz) / 2;
        if (sel) {
            ui_gfx.fillRoundedRect(ctx.surf, badge, @min(th.radius_card, badge_sz / 4), th.accent);
            ui_gfx.drawIcon(ctx.surf, .folder, ix, iy, isz, th.accent_fg, th.accent);
        } else {
            fillSoftBadge(ctx, badge, @min(th.radius_card, badge_sz / 4));
            ui_gfx.drawIcon(ctx.surf, .folder, ix, iy, isz, th.ink, th.surface_alt);
        }
        cur = bs.rest.splitLeft(if (compact) 10 else 16).rest;
    }
    const chev_sz: u16 = if (compact) 12 else 16;
    if (cur.w > chev_sz + 16) {
        const cs = cur.splitRight(chev_sz +| 6);
        ui_gfx.drawChevron(ctx.surf, cs.right.x +| 4, cs.right.y +| (cs.right.h -| chev_sz) / 2, chev_sz, .right, if (sel) th.ink else th.muted, card_bg);
        cur = cs.rest;
    }
    const title_font = if (compact) ctx.font(.body) else ctx.font(.heading);
    const title_w = @min(cur.w, ui_gfx.measureText(title_font, entry.title()) +| 16);
    const ts = cur.splitLeft(title_w);
    ui_gfx.drawTextAligned(ctx.surf, title_font, ts.left, entry.title(), .left, th.ink, card_bg);
    if (ts.rest.w > 40) {
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), ts.rest, "SD Card & Folders", .left, th.muted, card_bg);
    }
}

fn drawFwappSection(
    app: *const launcher_app.LauncherApp,
    ctx: RenderCtx,
    lo: *const layout.Layout,
    fwapp_total: usize,
) usize {
    const th = ctx.theme;
    ui_gfx.drawRule(ctx.surf, lo.mid_header.x, lo.mid_rule_y, lo.mid_header.w, th.border, false);
    const sec_lbl = if (app.shade.simple_mode) "INSTALLED APPS" else "MPU SANDBOX APPS";
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.mid_header_left, sec_lbl, .left, th.muted, th.bg);
    if (!lo.mid_header_right.isEmpty()) {
        var cbuf: [24]u8 = undefined;
        var cw = ui_gfx.fmt.SliceWriter.init(&cbuf);
        cw.writeUint(fwapp_total);
        cw.writeSlice(if (app.shade.simple_mode) " APPS" else " .FWAPP");
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.mid_header_right, cw.written(), .right, th.muted, th.bg);
    }
    var drawn: usize = 0;
    for (app.reg.entries[0..app.reg.count], 0..) |*entry, idx| {
        if (entry.kind != .third_party_fwapp) continue;
        if (drawn >= 3) break;
        const tile = lo.fwapp_tiles[drawn];
        if (!tile.isEmpty()) {
            const sel = app.nav_focus_visible and (idx == app.reg.selected_index);
            const bg = if (sel) th.surface else th.bg;
            ui_gfx.drawCardElevated(ctx.surf, tile, th.radius_card, bg, if (sel) th.border_strong else th.border, if (sel) th.card_elevation else 1);
            const inner = tile.insetXY(16, 14);
            const s1 = inner.splitTop(30);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), s1.top, entry.title(), .left, th.ink, bg);
            const s2 = s1.rest.splitTop(24);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), s2.top, entry.version(), .left, th.muted, bg);
            const badge_r = s2.rest.splitBottom(@min(32, s2.rest.h)).bottom;
            const badge_w = @min(badge_r.w, 168);
            const badge_txt = if (app.shade.simple_mode)
                (if (entry.signature_verified) "Verified" else "Dev Mode")
            else
                (if (entry.signature_verified) "MPU VERIFIED" else "DEV UNSIGNED");
            drawThemedPill(ctx, badge_r.splitLeft(badge_w).left, ctx.font(.caption), badge_txt, entry.signature_verified, bg);
        }
        drawn += 1;
    }
    return drawn;
}

noinline fn drawCurrentlyReadingHero(
    ctx: RenderCtx,
    lo: *const layout.Layout,
    latest_book: ?*const recent.RecentItem,
) void {
    const th = ctx.theme;
    ui_gfx.drawRule(ctx.surf, lo.mid_header.x, lo.mid_rule_y, lo.mid_header.w, th.border, false);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.mid_header_left, "CURRENTLY READING", .left, th.muted, th.bg);
    if (lo.hero_card.isEmpty()) return;
    const card_bg = th.bg;
    const has_book = latest_book != null;
    ui_gfx.drawCardElevated(
        ctx.surf,
        lo.hero_card,
        th.radius_card,
        card_bg,
        if (has_book) th.border_strong else th.border,
        if (has_book) th.card_elevation else 1,
    );
    const title_font = if (lo.compact) ctx.font(.body) else ctx.font(.heading);
    const sub_font = if (lo.compact) ctx.font(.caption) else ctx.font(.body);
    const pill_font = if (lo.compact) ctx.font(.caption) else ctx.font(.body);
    const book = latest_book orelse {
        // Honest empty state: never fabricate a book cover, title, or progress percentage.
        if (!lo.hero_cover.isEmpty()) {
            const med_sz: u16 = @min(if (lo.compact) @as(u16, 60) else 96, @min(lo.hero_cover.w, lo.hero_cover.h));
            const med = Rect.init(
                lo.hero_cover.x +| (lo.hero_cover.w -| med_sz) / 2,
                lo.hero_cover.y +| (lo.hero_cover.h -| med_sz) / 2,
                med_sz,
                med_sz,
            );
            fillSoftBadge(ctx, med, @min(th.radius_card, med_sz / 4));
            const isz: u16 = @min(if (lo.compact) @as(u16, 28) else 44, med_sz -| 16);
            ui_gfx.drawIcon(ctx.surf, .book, med.x +| (med.w -| isz) / 2, med.y +| (med.h -| isz) / 2, isz, th.muted, th.surface_alt);
        }
        if (lo.hero_body.isEmpty()) return;
        const hb = lo.hero_body;
        const t_h: u16 = if (lo.compact) 32 else 42;
        const s_h: u16 = if (lo.compact) 24 else 30;
        const g1: u16 = if (lo.compact) 4 else 8;
        const g2: u16 = if (lo.compact) 10 else 22;
        const p_h: u16 = if (!lo.hero_resume_pill.isEmpty()) lo.hero_resume_pill.h else 0;
        const block_h: u16 = t_h +| g1 +| s_h +| (if (p_h > 0) g2 +| p_h else 0);
        const start_y: u16 = hb.y +| (hb.h -| block_h) / 2;
        ui_gfx.drawTextAligned(ctx.surf, title_font, Rect.init(hb.x, start_y, hb.w, t_h), "No book open", .left, th.ink, card_bg);
        ui_gfx.drawTextAligned(ctx.surf, sub_font, Rect.init(hb.x, start_y +| t_h +| g1, hb.w, s_h), "Select a book in E-Reader to begin", .left, th.muted, card_bg);
        if (p_h > 0) {
            const cta_r = Rect.init(hb.x, start_y +| t_h +| g1 +| s_h +| g2, lo.hero_resume_pill.w, p_h);
            drawThemedPill(ctx, cta_r, pill_font, "Open E-Reader", true, card_bg);
        }
        return;
    };
    const book_title = book.label();
    const book_sub = book.subtitle();
    const progress_pct: ?u8 = parsePercent(book_sub);
    if (!lo.hero_cover.isEmpty()) {
        drawSculptedBookCover(ctx, lo.hero_cover, book_title);
    }
    if (lo.hero_body.isEmpty()) return;
    ui_gfx.drawTextAligned(ctx.surf, title_font, lo.hero_title, book_title, .left, th.ink, card_bg);
    if (book_sub.len > 0) {
        ui_gfx.drawTextAligned(ctx.surf, sub_font, lo.hero_subtitle, book_sub, .left, th.muted, card_bg);
    }
    // Only draw progress bar and % when a real parsed progress percentage exists.
    if (progress_pct) |pct| {
        if (!lo.hero_progress_bar.isEmpty()) {
            const bar = lo.hero_progress_bar;
            const permille: u16 = @as(u16, pct) * 10;
            ui_gfx.drawProgressBar(ctx.surf, bar, permille, th.accent, th.track, th.border, false);
            const fill_w: u16 = @intCast((@as(u32, bar.w -| 2) * permille) / 1000);
            if (fill_w > 0) {
                ui_gfx.fillCircleAA(
                    ctx.surf,
                    @as(i32, bar.x) + 1 + fill_w,
                    @as(i32, bar.y) + @as(i32, bar.h / 2),
                    @as(i32, @max(bar.h / 2, 5)),
                    th.accent,
                    card_bg,
                );
            }
        }
        if (!lo.hero_progress_pct.isEmpty()) {
            var pbuf: [8]u8 = undefined;
            const ptxt = ui_gfx.fmt.fmtPercent(&pbuf, pct);
            ui_gfx.drawTextAligned(ctx.surf, if (lo.compact) ctx.font(.caption) else ctx.font(.body), lo.hero_progress_pct, ptxt, .left, th.ink, card_bg);
        }
    }
    // Action pill: clean Resume CTA
    if (!lo.hero_resume_pill.isEmpty()) {
        drawThemedPill(ctx, lo.hero_resume_pill, pill_font, "Resume", true, card_bg);
    }
}

fn drawSculptedBookCover(ctx: RenderCtx, cov: Rect, title: []const u8) void {
    const th = ctx.theme;
    const cov_r: u16 = @min(th.radius_card / 2, 6);
    // Subtle layered offset shadow + page-block edge
    if (th.card_elevation >= 1) {
        const sh_r = Rect.init(cov.x +| 5, cov.y +| 6, cov.w, cov.h);
        ui_gfx.fillRoundedRectDither(ctx.surf, sh_r, cov_r, 196);
    }
    const pages = Rect.init(cov.x +| 4, cov.y +| 3, cov.w -| 4, cov.h -| 4);
    ui_gfx.fillRoundedRect(ctx.surf, pages, cov_r, th.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, pages, cov_r, 1, th.border);
    // Main cover panel with soft vertical tonal gradient
    const face = Rect.init(cov.x, cov.y, cov.w -| 4, cov.h);
    ui_gfx.drawGradientBand(ctx.surf, face, 248, 218, true);
    ui_gfx.strokeRoundedRect(ctx.surf, face, cov_r, 2, th.border_strong);
    // Cloth spine + hinge crease + subtle edge highlight
    const spine_w: u16 = @max(@min(cov.w / 9, 18), 10);
    const spine = face.splitLeft(spine_w).left;
    ui_gfx.fillRoundedRect(ctx.surf, spine, @min(cov_r, 4), th.accent);
    ctx.surf.fillRect(Rect.init(spine.right() -| 4, spine.y, 4, spine.h), th.accent);
    ctx.surf.vline(spine.right(), face.y +| 2, face.h -| 4, th.muted);
    ctx.surf.vline(spine.right() +| 1, face.y +| 2, face.h -| 4, th.surface);
    // Bookmark ribbon notch in top-right corner
    if (face.w > spine_w + 36) {
        ui_gfx.drawIcon(ctx.surf, .bookmark, face.right() -| 26, face.y +| 5, 20, th.ink, th.surface_alt);
    }
    // Interior editorial typography using real Liberation 2 Serif (book_body) or Sans caption
    const ix = spine.right() +| 8;
    const iw = face.right() -| ix -| 8;
    if (iw < 24 or face.h < 60) return;
    const rule_top_y = face.y +| @min(30, face.h / 6);
    ui_gfx.drawRule(ctx.surf, ix, rule_top_y, iw, th.ink, true);
    const cover_font = pickCoverFont(ctx, title, iw);
    const title_box = Rect.init(ix, rule_top_y +| 12, iw, face.h -| (rule_top_y -| face.y) -| 56);
    _ = ui_gfx.drawTextWrapped(ctx.surf, cover_font, title_box, title, .center, th.ink, th.surface_alt, 2);
    // Minimalist medallion motif + subtle footer rule
    if (face.h >= 150) {
        const mx: i32 = @as(i32, ix) + @as(i32, iw / 2);
        const my: i32 = @as(i32, face.bottom()) - 34;
        ui_gfx.strokeCircleAA(ctx.surf, mx, my, 10, 1, th.muted, th.surface_alt);
        ui_gfx.fillCircleAA(ctx.surf, mx, my, 3, th.ink, th.surface_alt);
        ui_gfx.drawRule(ctx.surf, ix, face.bottom() -| 16, iw, th.border, false);
    }
}

fn recentItemIcon(item: *const recent.RecentItem) ui_gfx.IconKind {
    return switch (item.kind) {
        .book_read => .book,
        .audio_play => .vinyl,
        .photo_capture => .camera,
        .app_launch => blk: {
            const aid = item.appId();
            if (std.mem.eql(u8, aid, "files")) break :blk .folder;
            if (std.mem.eql(u8, aid, "reader")) break :blk .book;
            if (std.mem.eql(u8, aid, "dap")) break :blk .music;
            if (std.mem.eql(u8, aid, "camera")) break :blk .camera;
            if (std.mem.eql(u8, aid, "settings")) break :blk .settings;
            break :blk .info;
        },
    };
}

noinline fn drawRecentActivity(app: *const launcher_app.LauncherApp, ctx: RenderCtx, lo: *const layout.Layout) void {
    const th = ctx.theme;
    if (lo.recent_header.isEmpty()) return;
    const items = app.recent_feed.slice();
    if (items.len == 0) {
        // RA8FW-2657 & RA8FW-2647: hide dead "No recent activity" placeholder box and show
        // compact, genuinely useful Quick Actions (Sleep / Setup Guide / Settings).
        if (!lo.recent_empty.isEmpty()) {
            ui_gfx.drawRule(ctx.surf, lo.recent_header.x, lo.recent_rule_y, lo.recent_header.w, th.border, false);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.recent_header_left, "QUICK ACTIONS", .left, th.muted, th.bg);
            const qbtns = interaction.emptyQuickActionRects(lo);
            const labels = [_][]const u8{ "Sleep & Lock", "Setup Guide", "Settings" };
            const qicons = [_]ui_gfx.IconKind{ .moon, .info, .settings };
            for (qbtns, 0..) |r, i| {
                if (r.isEmpty()) continue;
                ui_gfx.fillRoundedRect(ctx.surf, r, th.radius_card, th.surface);
                ui_gfx.strokeRoundedRect(ctx.surf, r, th.radius_card, 1, th.border_strong);
                const isz: u16 = if (lo.compact) 18 else 22;
                const ix = r.x +| 14;
                const iy = r.y +| (r.h -| isz) / 2;
                if (r.w > isz + 40) {
                    ui_gfx.drawIcon(ctx.surf, qicons[i], ix, iy, isz, th.ink, th.surface);
                    ui_gfx.drawTextAligned(ctx.surf, if (lo.compact) ctx.font(.caption) else ctx.font(.body), Rect.init(ix +| isz +| 8, r.y, r.right() -| (ix +| isz +| 16), r.h), labels[i], .left, th.ink, th.surface);
                } else {
                    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), r.insetXY(6, 0), labels[i], .center, th.ink, th.surface);
                }
            }
        }
        return;
    }
    ui_gfx.drawRule(ctx.surf, lo.recent_header.x, lo.recent_rule_y, lo.recent_header.w, th.border, false);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.recent_header_left, "RECENT ACTIVITY", .left, th.muted, th.bg);
    if (!lo.recent_header_right.isEmpty()) {
        var rbuf: [24]u8 = undefined;
        var rw = ui_gfx.fmt.SliceWriter.init(&rbuf);
        rw.writeUint(items.len);
        rw.writeSlice(" RECENT");
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.recent_header_right, rw.written(), .right, th.muted, th.bg);
    }
    const row_bg = th.bg;
    for (items, 0..) |*item, i| {
        if (i >= lo.recent_rows.len) break;
        const row = lo.recent_rows[i];
        if (row.isEmpty()) break;
        ui_gfx.drawCardElevated(ctx.surf, row, @min(th.radius_card, 14), row_bg, th.border, if (th.card_elevation > 0) 1 else 0);
        const inner = row.insetXY(12, 8);
        const badge_sz: u16 = @min(if (lo.compact) @as(u16, 30) else 40, inner.h);
        const r_icon = recentItemIcon(item);
        var cur = inner;
        if (cur.w > badge_sz + 32) {
            const bs = cur.splitLeft(badge_sz);
            const b_rect = Rect.init(bs.left.x, bs.left.y +| (bs.left.h -| badge_sz) / 2, badge_sz, badge_sz);
            fillSoftBadge(ctx, b_rect, @min(th.radius_card / 2, 10));
            const isz: u16 = @min(if (lo.compact) @as(u16, 18) else 24, badge_sz -| 6);
            ui_gfx.drawIcon(ctx.surf, r_icon, b_rect.x +| (b_rect.w -| isz) / 2, b_rect.y +| (b_rect.h -| isz) / 2, isz, th.ink, th.surface_alt);
            cur = bs.rest.splitLeft(12).rest;
        }
        const chev_sz: u16 = 14;
        if (cur.w > chev_sz + 16) {
            const cs = cur.splitRight(chev_sz +| 10);
            ui_gfx.drawChevron(ctx.surf, cs.right.right() -| chev_sz, cs.right.y +| (cs.right.h -| chev_sz) / 2, chev_sz, .right, th.muted, row_bg);
            cur = cs.rest;
        }
        const label_font = if (lo.compact) ctx.font(.caption) else ctx.font(.body);
        if (cur.w >= 260 and item.subtitle().len > 0) {
            const split = cur.splitLeft(cur.w * 55 / 100);
            ui_gfx.drawTextAligned(ctx.surf, label_font, split.left, item.label(), .left, th.ink, row_bg);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), split.rest.splitLeft(10).rest, item.subtitle(), .right, th.muted, row_bg);
        } else {
            ui_gfx.drawTextAligned(ctx.surf, label_font, cur, item.label(), .left, th.ink, row_bg);
        }
    }
}

noinline fn drawNowPlayingMiniBar(
    app: *const launcher_app.LauncherApp,
    ctx: RenderCtx,
    bar: Rect,
    pp_btn: Rect,
    compact: bool,
) void {
    const th = ctx.theme;
    const live = &app.live_audio;
    const route_lbl = live.route.label();
    const has_track = live.playing or live.title().len > 0;
    if (has_track) {
        const bar_rad = @min(th.radius_pill, bar.h / 2);
        ui_gfx.drawCardElevated(ctx.surf, bar, bar_rad, th.surface, th.border_strong, th.card_elevation);
        const inner = bar.insetXY(14, 6);
        const cy: i32 = @as(i32, bar.y) + @as(i32, bar.h / 2);
        // AA sculpted vinyl disc on left
        const disc_r: i32 = if (compact) 16 else 20;
        var cur = inner;
        if (cur.w > @as(u16, @intCast(disc_r * 2 + 24))) {
            const ds = cur.splitLeft(@intCast(disc_r * 2 + 12));
            const cx: i32 = @as(i32, ds.left.x) + disc_r;
            ui_gfx.fillCircleAA(ctx.surf, cx, cy, disc_r, th.accent, th.surface);
            ui_gfx.strokeCircleAA(ctx.surf, cx, cy, @divTrunc(disc_r * 2, 3), 2, th.border, th.accent);
            ui_gfx.fillCircleAA(ctx.surf, cx, cy, @max(@divTrunc(disc_r, 4), 4), th.accent_fg, th.accent);
            cur = ds.rest;
        }
        // Dedicated interactive Pause / Play circular button on right (`pp_btn` single-source hitbox)
        if (!pp_btn.isEmpty() and cur.right() > pp_btn.x) {
            const bx: i32 = @as(i32, pp_btn.x) + @as(i32, pp_btn.w / 2);
            const btn_r: i32 = @min(@as(i32, @min(pp_btn.w, pp_btn.h) / 2) - 2, disc_r);
            const btn_fill = if (live.playing) th.accent else th.bg;
            const btn_fg = if (live.playing) th.accent_fg else th.ink;
            ui_gfx.fillCircleAA(ctx.surf, bx, cy, btn_r, btn_fill, th.surface);
            if (!live.playing) {
                ui_gfx.strokeCircleAA(ctx.surf, bx, cy, btn_r, 2, th.border_strong, th.surface);
            }
            const isz: u16 = if (compact) 16 else 22;
            const icon: ui_gfx.IconKind = if (live.playing) .pause else .play;
            ui_gfx.drawIcon(ctx.surf, icon, @intCast(@max(bx - @as(i32, isz / 2), 0)), @intCast(@max(cy - @as(i32, isz / 2), 0)), isz, btn_fg, btn_fill);
            cur.w = pp_btn.x -| cur.x -| 8;
        }
        const track_title = if (live.title().len > 0) live.title() else "Audio playing";
        var sbuf: [96]u8 = undefined;
        var sw = ui_gfx.fmt.SliceWriter.init(&sbuf);
        if (!live.playing) {
            sw.writeSlice("Paused");
            sw.writeDotSep();
        }
        if (live.artist().len > 0) {
            sw.writeSlice(live.artist());
            sw.writeDotSep();
            sw.writeSlice(route_lbl);
        } else if (live.desktop_amp_active) {
            sw.writeSlice("High Gain");
            sw.writeDotSep();
            sw.writeSlice(route_lbl);
        } else {
            sw.writeSlice(route_lbl);
        }
        const ts = cur.splitTop(cur.h * 55 / 100);
        ui_gfx.drawTextAligned(ctx.surf, if (compact) ctx.font(.caption) else ctx.font(.body), ts.top, track_title, .left, th.ink, th.surface);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), ts.rest, sw.written(), .left, th.muted, th.surface);
    } else {
        // Honest idle audio dock with clear "Open Music" cue (no ambiguous duplicate arrows)
        const dock = bar.insetXY(0, if (compact) 2 else 6);
        const dock_rad = @min(th.radius_pill, dock.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, dock, dock_rad, th.surface);
        ui_gfx.strokeRoundedRect(ctx.surf, dock, dock_rad, 1, th.border);
        const inner = dock.insetXY(14, 4);
        var cur = inner;
        const isz: u16 = if (compact) 22 else 28;
        if (cur.w > isz + 24) {
            const is = cur.splitLeft(isz +| 10);
            const disc_r: i32 = @max(@as(i32, isz / 2) - 1, 8);
            const cx: i32 = @as(i32, is.left.x) + @as(i32, isz / 2);
            const cy: i32 = @as(i32, is.left.y) + @as(i32, is.left.h / 2);
            ui_gfx.strokeCircleAA(ctx.surf, cx, cy, disc_r, 2, th.muted, th.surface);
            ui_gfx.strokeCircleAA(ctx.surf, cx, cy, @max(@divTrunc(disc_r, 2), 4), 2, th.muted, th.surface);
            ui_gfx.fillCircleAA(ctx.surf, cx, cy, 2, th.muted, th.surface);
            cur = is.rest;
        }
        const cue_w: u16 = if (compact) 68 else 108;
        if (cur.w > cue_w + 32) {
            const cs = cur.splitRight(cue_w);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), cs.right, "Open Music", .right, th.muted, th.surface);
            cur = cs.rest;
        }
        var sbuf: [64]u8 = undefined;
        var sw = ui_gfx.fmt.SliceWriter.init(&sbuf);
        sw.writeSlice("Audio idle");
        sw.writeDotSep();
        sw.writeSlice(route_lbl);
        ui_gfx.drawTextAligned(ctx.surf, if (compact) ctx.font(.caption) else ctx.font(.body), cur, sw.written(), .left, th.ink_soft, th.surface);
    }
}

noinline fn drawQuickShade(app: *const launcher_app.LauncherApp, ctx: RenderCtx, lo: *const layout.Layout) void {
    const th = ctx.theme;
    const panel = lo.shade_panel;
    if (panel.isEmpty()) return;
    // Clean noise-free tint over viewport below QuickShade (no coarse checkerboard scrim - RA8FW-2648)
    // + smooth drop border so underlying app stays cleanly readable.
    const shade_rad: u16 = @min(@as(u16, 24), panel.h / 4);
    const scrim_y: u16 = panel.bottom() -| shade_rad;
    if (!th.no_dither and scrim_y < ctx.surf.height()) {
        const below_r = Rect.init(0, scrim_y, ctx.surf.width(), ctx.surf.height() - scrim_y);
        ui_gfx.primitives.fillRectSoftTint(ctx.surf, below_r, th.isDark());
    }
    if (!lo.shade_shadow.isEmpty()) {
        const sh = lo.shade_shadow.clamp(ctx.surf.width(), ctx.surf.height());
        const fade_h: u16 = @min(sh.h, 12);
        for (0..fade_h) |sdy_idx| {
            const sdy: u16 = @intCast(sdy_idx);
            const cov: u5 = @intCast((@as(u32, fade_h - sdy) * 4 + fade_h / 2) / fade_h);
            if (cov == 0) break;
            var sx: u16 = sh.x;
            while (sx < sh.right()) : (sx += 1) {
                ctx.surf.blendPixelCov16(sx, sh.y +| sdy, ui_gfx.Color.black, th.bg, cov);
            }
        }
    }
    // Paper shade sheet with smooth rounded bottom corners + flush top header band.
    // Omit flush screen-edge vertical side strokes so borders don't abruptly appear below header.
    ui_gfx.fillRoundedRect(ctx.surf, panel, shade_rad, th.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, panel, shade_rad, 2, th.border_strong);
    ctx.surf.fillRect(Rect.init(panel.x, panel.y, panel.w, @min(shade_rad +| 4, panel.h)), th.bg);
    if (panel.x == 0 and panel.w >= ctx.surf.width() and panel.h > shade_rad) {
        const side_h = panel.h -| shade_rad;
        ctx.surf.fillRect(Rect.init(0, panel.y, 2, side_h), th.bg);
        ctx.surf.fillRect(Rect.init(panel.w -| 2, panel.y, 2, side_h), th.bg);
    }
    if (!lo.shade_header_band.isEmpty()) {
        ui_gfx.fillRectDither(ctx.surf, lo.shade_header_band, th.surface.toGray8());
        ui_gfx.drawRule(ctx.surf, lo.margin_x, lo.shade_header_band.bottom(), panel.w -| (lo.margin_x *| 2), th.border, false);
    }
    // Centered drag handle pill at bottom of shade
    // 4 Tappable Frontlight Presets (Off / Night / Reading / Daylight)
    const preset_specs = [_]struct { label: []const u8, w: u8, c: u8 }{
        .{ .label = "Off", .w = 0, .c = 0 },
        .{ .label = "Night", .w = 45, .c = 5 },
        .{ .label = "Reading", .w = 40, .c = 40 },
        .{ .label = "Daylight", .w = 15, .c = 75 },
    };
    for (lo.shade_presets, 0..) |pill_r, i| {
        if (pill_r.isEmpty()) continue;
        const ps = preset_specs[i];
        const is_sel = (app.shade.frontlight_warm_pct == ps.w and app.shade.frontlight_cool_pct == ps.c);
        drawThemedPill(ctx, pill_r, ctx.font(.caption), ps.label, is_sel, th.bg);
    }
    // 3 Commuter / Accessibility Quick Pills (Airplane Mode, Dark Mode, Rotation Lock)
    const extra_specs = [_]struct { label: []const u8, active: bool }{
        .{ .label = if (app.shade.airplane_mode) "Airplane On" else "Airplane", .active = app.shade.airplane_mode },
        .{ .label = if (app.shade.dark_mode) "Dark On" else "Dark Mode", .active = app.shade.dark_mode },
        .{ .label = if (app.shade.rotation_locked) "Rot Locked" else "Auto Rotate", .active = app.shade.rotation_locked },
    };
    for (lo.shade_extra_pills, 0..) |pill_r, i| {
        if (pill_r.isEmpty()) continue;
        drawThemedPill(ctx, pill_r, ctx.font(.caption), extra_specs[i].label, extra_specs[i].active, th.bg);
    }
    if (!lo.shade_handle.isEmpty()) {
        ui_gfx.fillRoundedRect(ctx.surf, lo.shade_handle, lo.shade_handle.h / 2, th.muted);
    }
    // Header title + consistent Title Case quick action pills (`RA8FW-2648`)
    const hdr_bg = th.surface;
    ui_gfx.drawTextAligned(ctx.surf, if (lo.compact) ctx.font(.body) else ctx.font(.heading), lo.shade_title, "Quick Controls", .left, th.ink, hdr_bg);
    const mic_tile = interaction.micMuteTileRect(lo);
    if (!mic_tile.isEmpty()) {
        const muted = app.shade.mic_muted;
        const m_lbl = if (muted) "Mic Muted" else if (app.shade.mic_active) "Mic Live" else "Mic Mute";
        drawThemedPill(ctx, mic_tile, ctx.font(.caption), m_lbl, muted or app.shade.mic_active, hdr_bg);
    }
    shade_render.drawHoldLockPill(ctx, lo, app.shade.pocket_hold_enabled);
    shade_render.drawMediaVolumeStripEx(ctx, lo, app.live_audio.playing, app.live_audio.title(), app.live_audio.volume_half_db, app.live_audio.volume_muted, app.shade.volume_display_0_100);
    const cr_tile = interaction.cleanRefreshTileRect(lo);
    if (!cr_tile.isEmpty()) {
        const cr_rad = @min(th.radius_pill, cr_tile.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, cr_tile, cr_rad, th.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, cr_tile, cr_rad, 2, th.border_strong);
        const icon_sz: u16 = if (lo.compact) 16 else 20;
        const cr_lbl = if (lo.compact) "Clean Screen" else "Clean Refresh";
        const lbl_w = ui_gfx.measureText(ctx.font(.caption), cr_lbl);
        const gap_ic: u16 = 8;
        const group_w = @min(icon_sz +| gap_ic +| lbl_w, cr_tile.w -| 16);
        const gx: u16 = cr_tile.x +| (cr_tile.w -| group_w) / 2;
        const icon_y: u16 = cr_tile.y +| (cr_tile.h -| icon_sz) / 2;
        ui_gfx.drawIcon(ctx.surf, .refresh, gx, icon_y, icon_sz, th.ink, th.bg);
        const tx: u16 = gx +| icon_sz +| gap_ic;
        const tw: u16 = cr_tile.right() -| tx -| 8;
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(tx, cr_tile.y, tw, cr_tile.h), cr_lbl, .left, th.ink, th.bg);
    }
    const close_r = interaction.shadeClosePillRect(lo);
    if (!close_r.isEmpty()) {
        const c_rad = @min(th.radius_pill, close_r.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, close_r, c_rad, th.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, close_r, c_rad, 2, th.border_strong);
        const c_sz: u16 = if (lo.compact) 14 else 18;
        ui_gfx.drawIcon(ctx.surf, .close, close_r.x +| (close_r.w -| c_sz) / 2, close_r.y +| (close_r.h -| c_sz) / 2, c_sz, th.ink, th.bg);
    }
    // Frontlight section eyebrow + discoverable long-press hint
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.shade_eyebrow_left, "FRONTLIGHT", .left, th.muted, th.bg);
    if (!lo.shade_eyebrow_right.isEmpty()) {
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.shade_eyebrow_right, "Hold tile: Settings", .right, th.muted, th.bg);
    }
    // Unified Frontlight Sliders: Warm (.warmth) & Bright (.sun)
    drawShadeSliderRow(ctx, lo.shade_warm_icon, lo.shade_warm_label, lo.shade_warm_slider, lo.shade_warm_pct, lo.compact, .warmth, "Warm", app.shade.frontlight_warm_pct);
    drawShadeSliderRow(ctx, lo.shade_cool_icon, lo.shade_cool_label, lo.shade_cool_slider, lo.shade_cool_pct, lo.compact, .sun, "Bright", app.shade.frontlight_cool_pct);
    ui_gfx.drawRule(ctx.surf, lo.margin_x, lo.shade_divider_y, panel.w -| (lo.margin_x *| 2), th.border, false);
    // 4 Tactile Pill-Styled Quick Toggle Cards
    const route_icon: ui_gfx.IconKind = switch (app.shade.audio_route) {
        .bal_4_4mm => .jack_44,
        .se_3_5mm => .jack_35,
        .bluetooth => .bluetooth,
        .usb_dac => .music,
    };
    const tiles = [_]struct {
        title: []const u8,
        sub: []const u8,
        icon: ui_gfx.IconKind,
        active: bool,
        is_wifi: bool,
    }{
        .{
            .title = "Wi-Fi",
            .sub = if (app.shade.wifi_enabled)
                "ON"
            else
                "OFF",
            .icon = .wifi,
            .active = app.shade.wifi_enabled,
            .is_wifi = true,
        },
        .{
            .title = "Bluetooth",
            .sub = if (app.shade.bt_enabled)
                "ON"
            else
                "OFF",
            .icon = .bluetooth,
            .active = app.shade.bt_enabled,
            .is_wifi = false,
        },
        .{
            .title = app.shade.audio_route.label(),
            .sub = if (app.shade.desktop_amp_active) "HIGH GAIN" else "OUTPUT",
            .icon = route_icon,
            .active = app.shade.desktop_amp_active,
            .is_wifi = false,
        },
        .{
            .title = if (app.shade.simple_mode) app.shade.refresh_mode.plainLabel() else app.shade.refresh_mode.label(),
            .sub = if (app.shade.simple_mode) app.shade.refresh_mode.label() else "REFRESH",
            .icon = .refresh,
            .active = false,
            .is_wifi = false,
        },
    };
    for (tiles, 0..) |t, i| {
        const r = lo.shade_toggles[i];
        if (r.isEmpty()) continue;
        const bg = if (t.active) th.accent else th.bg;
        const fg = if (t.active) th.accent_fg else th.ink;
        const sub_fg = if (t.active) Color.blend4(th.accent_fg, th.accent, 11) else th.muted;
        const border = if (t.active) th.accent else th.border_strong;
        ui_gfx.drawCardElevated(ctx.surf, r, th.radius_card, bg, border, if (t.active) th.card_elevation else 1);
        const isz: u16 = if (lo.compact) 24 else 32;
        const icon_fg = if (t.active) th.accent_fg else th.muted;
        if (r.w >= isz + 8) {
            const ix = r.x +| (r.w -| isz) / 2;
            const iy = r.y +| 14;
            if (t.is_wifi) {
                // Consistent OFF tone matching Bluetooth OFF (`th.muted` across all 3 arcs when OFF).
                const wifi_bars: u8 = if (!t.active or app.shade.radios_attached) 3 else 0;
                ui_gfx.drawWifiIcon(ctx.surf, ix, iy, isz, wifi_bars, icon_fg, bg);
            } else {
                ui_gfx.drawIcon(ctx.surf, t.icon, ix, iy, isz, icon_fg, bg);
            }
        }
        const txt_pad: u16 = if (lo.compact) 4 else 10;
        const title_r = Rect.init(r.x +| txt_pad, r.y +| (if (lo.compact) @as(u16, 44) else 50), r.w -| (txt_pad *| 2), 26);
        const sub_r = Rect.init(r.x +| txt_pad, r.y +| 76, r.w -| (txt_pad *| 2), 20);
        ui_gfx.drawTextAligned(ctx.surf, if (lo.compact) ctx.font(.caption) else ctx.font(.body), title_r, t.title, .center, fg, bg);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), sub_r, t.sub, .center, sub_fg, bg);
    }
}

fn drawShadeSliderRow(
    ctx: RenderCtx,
    icon_r: Rect,
    label_r: Rect,
    slider_r: Rect,
    pct_r: Rect,
    compact: bool,
    icon: ui_gfx.IconKind,
    label: []const u8,
    pct: u8,
) void {
    const th = ctx.theme;
    const clamped: u8 = @min(pct, 100);
    if (!icon_r.isEmpty()) {
        const isz = @min(icon_r.w, icon_r.h);
        ui_gfx.drawIcon(ctx.surf, icon, icon_r.x, icon_r.y, isz, th.ink, th.bg);
    }
    const lbl_font = if (compact) ctx.font(.caption) else ctx.font(.body);
    if (!label_r.isEmpty()) {
        ui_gfx.drawTextAligned(ctx.surf, lbl_font, label_r, label, .left, th.ink, th.bg);
    }
    if (!slider_r.isEmpty() and slider_r.w >= 24) {
        ui_gfx.drawSlider(ctx.surf, slider_r, clamped, th.accent, th.bg, th.track);
    }
    if (!pct_r.isEmpty()) {
        var buf: [8]u8 = undefined;
        const txt = ui_gfx.fmt.fmtPercent(&buf, clamped);
        ui_gfx.drawTextAligned(ctx.surf, lbl_font, pct_r, txt, .right, th.ink, th.bg);
    }
}

fn fillSoftBadge(ctx: RenderCtx, r: Rect, radius: u16) void {
    const th = ctx.theme;
    ui_gfx.fillRoundedRectDither(ctx.surf, r, radius, th.surface.toGray8());
    if (th.prefer_borders) {
        ui_gfx.strokeRoundedRect(ctx.surf, r, radius, 1, th.border);
    }
}

noinline fn drawThemedPill(ctx: RenderCtx, r: Rect, font_id: ui_gfx.FontId, text: []const u8, filled: bool, parent_bg: Color) void {
    if (r.isEmpty()) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    const fill_c = if (filled) th.accent else th.surface;
    const text_c = if (filled) th.accent_fg else th.ink_soft;
    _ = parent_bg;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (!filled) {
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, th.border_strong);
    }
    ui_gfx.drawTextAligned(ctx.surf, font_id, r.insetXY(10, 0), text, .center, text_c, fill_c);
}

fn pickCoverFont(ctx: RenderCtx, title: []const u8, max_w: u16) ui_gfx.FontId {
    const book_f = ctx.font(.book_body);
    if (maxWordWidthPx(book_f, title) <= max_w) return book_f;
    return ctx.font(.caption);
}

fn maxWordWidthPx(font_id: ui_gfx.FontId, text: []const u8) u16 {
    var best: u16 = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |word| {
        best = @max(best, ui_gfx.measureText(font_id, word));
    }
    return best;
}

fn findLatestActivity(app: *const launcher_app.LauncherApp, kind: recent.ActivityKind) ?*const recent.RecentItem {
    for (app.recent_feed.slice()) |*item| {
        if (item.kind == kind) return item;
    }
    return null;
}

fn formatCoreSubtitle(
    app: *const launcher_app.LauncherApp,
    icon: registry.TileIcon,
    latest_book: ?*const recent.RecentItem,
    latest_photo: ?*const recent.RecentItem,
    buf: *[64]u8,
) []const u8 {
    _ = app;
    return switch (icon) {
        .reader => if (latest_book) |b| blk: {
            var w = ui_gfx.fmt.SliceWriter.init(buf);
            w.writeSlice("Continue: ");
            w.writeSlice(b.label());
            break :blk w.written();
        } else "Library & Books",
        .music => "Hi-Res Audio",
        .camera => if (latest_photo) |p| blk: {
            var w = ui_gfx.fmt.SliceWriter.init(buf);
            w.writeSlice("Last: ");
            w.writeSlice(p.label());
            break :blk w.written();
        } else "Monochrome Camera",
        .settings => "Display & System",
        .folder => "SD Card & Folders",
        else => "App Module",
    };
}

fn parsePercent(s: []const u8) ?u8 {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] >= '0' and s[i] <= '9') {
            var val: u16 = 0;
            var j = i;
            while (j < s.len and s[j] >= '0' and s[j] <= '9') : (j += 1) {
                val = @min(val *| 10 +| (s[j] - '0'), 100);
            }
            if (j < s.len and s[j] == '%') {
                return @intCast(val);
            }
            i = j;
        }
    }
    return null;
}
test "launcher renderer draws 2x2 core cards, fwapp tiles, recent feed, and quick shade on gray4 with zero OOB" {
    const buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(1072, .gray4) * 1408);
    defer std.testing.allocator.free(buf);
    var surf = ui_gfx.Surface.init(1072, 1408, buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    var home = launcher_app.LauncherApp.init();
    const s1 = draw(&home, ctx);
    try std.testing.expectEqual(@as(usize, 5), s1.core_cards_drawn);
    try std.testing.expectEqual(@as(usize, 0), s1.fwapp_tiles_drawn);
    const crc_base = surf.crc32();

    home.handleAction(.{ .register_fwapp = .{
        .id = "chess.fwapp",
        .title = "E-Ink Chess",
        .version = "1.0.0",
        .signature_verified = true,
    } });
    home.handleAction(.{ .record_activity = .{
        .kind = .book_read,
        .app_id = "reader",
        .label = "Dune",
        .subtitle = "42%",
        .timestamp_s = 500,
    } });
    const s2 = draw(&home, ctx);
    try std.testing.expectEqual(@as(usize, 1), s2.fwapp_tiles_drawn);
    const crc_with_fwapp = surf.crc32();

    home.handleAction(.shade_open);
    home.handleAction(.shade_toggle_wifi);
    home.handleAction(.{ .shade_set_warm = 80 });
    const s3 = draw(&home, ctx);
    try std.testing.expect(s3.shade_open);
    const crc_shade = surf.crc32();

    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    try std.testing.expect(crc_base != crc_with_fwapp);
    try std.testing.expect(crc_with_fwapp != crc_shade);
}

test "launcher renderer supports honest empty hero, book progress, live audio, and compact viewports with zero OOB" {
    const buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(1072, .gray4) * 1408);
    defer std.testing.allocator.free(buf);
    var surf = ui_gfx.Surface.init(1072, 1408, buf, .gray4);
    const ctx_light = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    var home = launcher_app.LauncherApp.init();
    _ = draw(&home, ctx_light);
    const crc_empty = surf.crc32();

    // Book without a parsed % must render cleanly without fabricating a progress bar.
    home.handleAction(.{ .record_activity = .{
        .kind = .book_read,
        .app_id = "reader",
        .label = "Frankenstein",
        .subtitle = "Letter IV",
        .timestamp_s = 590,
    } });
    _ = draw(&home, ctx_light);
    const crc_book_no_pct = surf.crc32();
    try std.testing.expect(crc_book_no_pct != crc_empty);

    // Book with a real parsed % draws the progress bar and updates pixels cleanly.
    home.handleAction(.{ .record_activity = .{
        .kind = .book_read,
        .app_id = "reader",
        .label = "Frankenstein",
        .subtitle = "68% - Letter IV",
        .timestamp_s = 600,
    } });
    _ = draw(&home, ctx_light);
    const crc_book_with_pct = surf.crc32();
    try std.testing.expect(crc_book_with_pct != crc_book_no_pct);

    // Live audio playback switches mini-bar from honest idle dock to active Now Playing.
    home.syncAudioStatus(.{
        .playing = true,
        .title = "Blue in Green",
        .artist = "Miles Davis",
        .route = .bal_4_4mm,
        .desktop_amp_active = true,
    });
    _ = draw(&home, ctx_light);
    const crc_live_audio = surf.crc32();
    try std.testing.expect(crc_live_audio != crc_book_with_pct);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

    const cases = [_]struct { w: u16, h: u16, fmt: ui_gfx.PixelFormat, th: *const ui_gfx.Theme }{
        .{ .w = 1072, .h = 1408, .fmt = .gray4, .th = &ui_gfx.Theme.epaper_light },
        .{ .w = 480, .h = 800, .fmt = .gray4, .th = &ui_gfx.Theme.epaper_light },
    };

    for (cases) |c| {
        const bytes: usize = ui_gfx.Surface.bytesPerRow(c.w, c.fmt) * c.h;
        const fb = try std.testing.allocator.alloc(u8, bytes);
        defer std.testing.allocator.free(fb);
        var s = ui_gfx.Surface.init(c.w, c.h, fb, c.fmt);
        const ctx = RenderCtx{ .surf = &s, .theme = c.th };

        home.shade.open = false;
        const s_home = draw(&home, ctx);
        try std.testing.expectEqual(@as(usize, 5), s_home.core_cards_drawn);
        const crc_home = s.crc32();

        home.shade.open = true;
        const s_shade = draw(&home, ctx);
        try std.testing.expect(s_shade.shade_open);
        try std.testing.expect(s.crc32() != crc_home);
        try std.testing.expectEqual(@as(u32, 0), s.oob_writes);
    }

    try std.testing.expectEqual(@as(?u8, 68), parsePercent("68% - Letter IV"));
    try std.testing.expectEqual(@as(?u8, 100), parsePercent("140%"));
    try std.testing.expectEqual(@as(?u8, null), parsePercent("No percent"));
}

test "launcher renderer handles narrow canvases across home grid and quick shade with zero OOB" {
    var home = launcher_app.LauncherApp.init();
    home.handleAction(.{ .register_fwapp = .{
        .id = "notes.fwapp",
        .title = "Notes",
        .version = "1.0.0",
        .signature_verified = true,
    } });
    for (0..4) |i| {
        home.handleAction(.{ .record_activity = .{
            .kind = .book_read,
            .app_id = "reader",
            .label = "Book",
            .subtitle = "Page",
            .timestamp_s = 100 + i,
        } });
    }
    home.shade.frontlight_warm_pct = 255;
    home.shade.frontlight_cool_pct = 255;

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
    };

    for (dims) |d| {
        const buf_len: usize = ui_gfx.Surface.bytesPerRow(d.w, .gray4) * d.h;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var surf = ui_gfx.Surface.init(d.w, d.h, buf, .gray4);
        const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

        home.shade.open = false;
        _ = draw(&home, ctx);
        home.shade.open = true;
        _ = draw(&home, ctx);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}

test "launcher and quick shade epaper_light preserve high-contrast paper background and crisp ink" {
    var home = launcher_app.LauncherApp.init();
    home.shade.wifi_enabled = true;
    home.shade.radios_attached = true;
    home.handleAction(.{ .record_activity = .{
        .kind = .book_read,
        .app_id = "reader",
        .label = "Dune",
        .subtitle = "42%",
        .timestamp_s = 700,
    } });

    const w: u16 = 480;
    const h: u16 = 800;
    const buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(w, .gray4) * h);
    defer std.testing.allocator.free(buf);
    var surf = ui_gfx.Surface.init(w, h, buf, .gray4);

    var crc_prev: u32 = 0;
    for ([_]bool{ false, true }) |shade_open| {
        home.shade.open = shade_open;
        _ = draw(&home, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
        const crc_now = surf.crc32();
        if (shade_open) try std.testing.expect(crc_now != crc_prev);
        crc_prev = crc_now;
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

        var dark_px: usize = 0;
        var bright_px: usize = 0;
        var py: u16 = 0;
        while (py < h) : (py += 4) {
            var px: u16 = 0;
            while (px < w) : (px += 4) {
                const g = surf.getPixel(px, py).toGray4();
                if (g <= 2) dark_px += 1;
                if (g >= 12) bright_px += 1;
            }
        }
        try std.testing.expect(bright_px > dark_px);
        try std.testing.expect(dark_px >= 60);
    }
}
