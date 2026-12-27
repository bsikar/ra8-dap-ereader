//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth responsive geometry (`Layout.compute`) shared by both
//! `src/apps/camera/render.zig` and `src/apps/camera/interaction.zig`.
//! Scales cleanly from `1072x1408` E-Paper down to `480x800` compact and
//! narrow fault-injection canvases without overlapping siblings or OOB rects.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub const Rect = ui_gfx.Rect;
pub const Theme = ui_gfx.Theme;

pub const max_visible_thumbs: usize = 6;

pub const Layout = struct {
    root: Rect = .{},

    // Viewfinder vertical zones
    hud_bar: Rect = .{},
    viewfinder: Rect = .{},
    filter_bar: Rect = .{},
    deck_bar: Rect = .{},

    // Top exposure HUD hitboxes & visual sub-rects
    hud_home_hit: Rect = .{},
    hud_preview_hit: Rect = .{},
    hud_ev_hit: Rect = .{},
    hud_mark: Rect = .{},
    hud_preview_pill: Rect = .{},
    hud_exposure: Rect = .{},
    hud_ev_pill: Rect = .{},

    // Viewfinder overlay zones (all clamped inside viewfinder)
    vf_frame: Rect = .{},
    vf_safe: Rect = .{},
    vf_histogram: Rect = .{},
    vf_notice: Rect = .{},
    vf_ev_scale: Rect = .{},
    vf_spec_badge: Rect = .{},

    // Monochrome filter pill strip (4 optical filters: STD, HI-CON, YELLOW, RED)
    filter_pills: [4]Rect = @splat(.{}),

    // Bottom Leica circular shutter deck hitboxes & visual cards
    deck_gallery_hit: Rect = .{},
    deck_shutter_hit: Rect = .{},
    deck_flash_hit: Rect = .{},
    deck_gallery_card: Rect = .{},
    deck_shutter_ring: Rect = .{},
    deck_flash_card: Rect = .{},

    // Gallery screen zones & hitboxes
    gal_header: Rect = .{},
    gal_back_hit: Rect = .{},
    gal_delete_hit: Rect = .{},
    gal_back_pill: Rect = .{},
    gal_title: Rect = .{},
    gal_delete_pill: Rect = .{},
    gal_photo_card: Rect = .{},
    gal_strip_rail: Rect = .{},
    gal_strip: Rect = .{},
    gal_thumbs: [max_visible_thumbs]Rect = @splat(.{}),
    gal_thumb_count: usize = 0,
    gal_modal: Rect = .{},
    gal_modal_cancel: Rect = .{},
    gal_modal_confirm: Rect = .{},

    pub fn compute(w: u16, h: u16, theme: *const Theme) Layout {
        var lo = Layout{ .root = Rect.init(0, 0, w, h) };
        if (w == 0 or h == 0) return lo;
        _ = theme;

        const compact = w < 640;

        // 1. Viewfinder vertical stack using Rect combinators
        const hud_h: u16 = @min(h, 72);
        const deck_h: u16 = if (h >= 140) 136 else 0;
        const filter_h: u16 = if (h >= 340) 68 else 0;

        const s_hud = lo.root.splitTop(hud_h);
        lo.hud_bar = s_hud.top;
        const s_deck = s_hud.rest.splitBottom(deck_h);
        lo.deck_bar = s_deck.bottom;
        const s_flt = s_deck.rest.splitBottom(filter_h);
        lo.filter_bar = s_flt.bottom;
        lo.viewfinder = s_flt.rest;

        // 2. Top exposure HUD hitboxes & non-overlapping visual slots
        if (lo.hud_bar.h >= 72) {
            const ev_hit_w: u16 = @min(@as(u16, 220), w / 3);
            const s_ev = lo.hud_bar.splitRight(ev_hit_w);
            lo.hud_ev_hit = s_ev.right;

            const pill_h: u16 = 40;
            const pill_y: u16 = lo.hud_bar.y +| (lo.hud_bar.h -| pill_h) / 2;
            const hud_pad: u16 = 16;
            const ev_pw: u16 = @min(@as(u16, 180), lo.hud_ev_hit.w -| hud_pad);
            if (ev_pw >= 64) {
                lo.hud_ev_pill = Rect.init((lo.hud_bar.right()) -| hud_pad -| ev_pw, pill_y, ev_pw, pill_h);
            }

            const home_w: u16 = if (compact) @min(@as(u16, 92), s_ev.rest.w / 3) else @min(@as(u16, 112), s_ev.rest.w / 3);
            const s_home = s_ev.rest.splitLeft(home_w +| hud_pad +| 8);
            lo.hud_home_hit = s_home.left;
            lo.hud_preview_hit = s_home.rest;
            if (home_w >= 64) {
                lo.hud_mark = Rect.init(hud_pad, pill_y, home_w, pill_h);
            }

            const after_mark = lo.hud_preview_hit.insetXY(4, 0);
            const prev_pw: u16 = if (compact) @min(@as(u16, 108), after_mark.w) else @min(@as(u16, 128), after_mark.w);
            if (w >= 380 and prev_pw >= 72) {
                const s_prev = after_mark.splitLeft(prev_pw);
                lo.hud_preview_pill = Rect.init(s_prev.left.x, pill_y, s_prev.left.w, pill_h);
                const after_prev = s_prev.rest.insetXY(8, 0);
                if (w >= 660 and after_prev.w >= 140) {
                    lo.hud_exposure = after_prev;
                }
            }
        }

        // 3. Viewfinder overlay geometry (non-overlapping inside framing ticks)
        if (lo.viewfinder.w >= 32 and lo.viewfinder.h >= 32) {
            const tick_ins: u16 = if (lo.viewfinder.w >= 320 and lo.viewfinder.h >= 240) 14 else 8;
            lo.vf_frame = lo.viewfinder.inset(tick_ins);
            const safe_x: u16 = if (compact) 28 else 44;
            const safe_y: u16 = if (compact) 30 else 48;
            lo.vf_safe = lo.viewfinder.insetXY(safe_x, safe_y);

            // Top row inside vf_safe: Notice banner (left) + Histogram card (right)
            const hist_w: u16 = if (lo.vf_safe.w >= 420) 224 else if (lo.vf_safe.w >= 260) 172 else 0;
            const hist_h: u16 = if (hist_w > 0 and lo.vf_safe.h >= 220) 114 else 0;
            if (hist_w > 0 and hist_h > 0) {
                const s_top = lo.vf_safe.splitTop(hist_h);
                const s_hr = s_top.top.splitRight(hist_w);
                lo.vf_histogram = s_hr.right;
                const notice_slot = s_hr.rest.splitRight(@min(@as(u16, 16), s_hr.rest.w)).rest.splitTop(48).top;
                if (notice_slot.w >= 96) lo.vf_notice = notice_slot;
            } else if (lo.vf_safe.w >= 96 and lo.vf_safe.h >= 64) {
                lo.vf_notice = lo.vf_safe.splitTop(48).top;
            }

            // Bottom row inside vf_safe: EV bias dial (left) + Spec badge (right)
            if (lo.vf_safe.h >= 200) {
                const bot_row = lo.vf_safe.splitBottom(44).bottom;
                const ev_w: u16 = if (lo.vf_safe.w >= 540) 312 else if (lo.vf_safe.w >= 360) 228 else 0;
                const spec_w: u16 = if (lo.vf_safe.w >= 540) 180 else if (lo.vf_safe.w >= 360) 144 else 0;
                if (ev_w > 0) {
                    const s_ev_b = bot_row.splitLeft(ev_w);
                    lo.vf_ev_scale = s_ev_b.left;
                    if (spec_w > 0 and s_ev_b.rest.w >= spec_w + 12) {
                        const sr = s_ev_b.rest.splitRight(spec_w).right;
                        lo.vf_spec_badge = Rect.init(sr.x, sr.y +| (sr.h -| 36), sr.w, 36);
                    }
                }
            }
        }

        // 4. Monochrome filter strip (4 equal pills via gridCell)
        if (!lo.filter_bar.isEmpty() and w >= 160) {
            const gap: u16 = if (compact) 10 else 16;
            const max_pill_w: u16 = 180;
            const avail_w: u16 = w -| (if (compact) @as(u16, 32) else 72);
            const pill_w: u16 = @min(max_pill_w, (avail_w -| gap * 3) / 4);
            if (pill_w >= 24) {
                const total_w: u16 = pill_w * 4 + gap * 3;
                const row_r = Rect.init((w -| total_w) / 2, lo.filter_bar.y +| 13, total_w, 42);
                for (0..4) |idx| {
                    lo.filter_pills[idx] = row_r.gridCell(4, 1, @intCast(idx), 0, gap, 0);
                }
            }
        }

        // 5. Bottom circular shutter deck hitboxes & visual cards
        if (!lo.deck_bar.isEmpty()) {
            const side_hit_w: u16 = @min(@as(u16, 220), w / 3);
            const s_l = lo.deck_bar.splitLeft(side_hit_w);
            const s_r = s_l.rest.splitRight(side_hit_w);
            lo.deck_gallery_hit = s_l.left;
            lo.deck_flash_hit = s_r.right;

            const sh_hit_w: u16 = @min(@as(u16, 152), s_r.rest.w);
            lo.deck_shutter_hit = Rect.init(
                s_r.rest.x +| (s_r.rest.w -| sh_hit_w) / 2,
                lo.deck_bar.y,
                sh_hit_w,
                lo.deck_bar.h,
            );

            const card_h: u16 = 84;
            const card_y: u16 = lo.deck_bar.y +| (lo.deck_bar.h -| card_h) / 2;
            const side_pad: u16 = if (compact) 12 else 24;
            const card_w: u16 = if (compact) @min(@as(u16, 140), lo.deck_gallery_hit.w -| side_pad * 2) else @min(@as(u16, 192), lo.deck_gallery_hit.w -| side_pad);
            if (w >= 260 and card_w >= 64) {
                lo.deck_gallery_card = Rect.init(side_pad, card_y, card_w, card_h);
            }
            if (w >= 440 and card_w >= 64) {
                lo.deck_flash_card = Rect.init(w -| side_pad -| card_w, card_y, card_w, card_h);
            }
            if (w >= 116) {
                const ring_d: u16 = if (compact) 88 else 104;
                lo.deck_shutter_ring = Rect.init(
                    (w -| ring_d) / 2,
                    lo.deck_bar.y +| (lo.deck_bar.h -| ring_d) / 2,
                    ring_d,
                    ring_d,
                );
            }
        }

        // 6. Gallery screen geometry (header, main photo card, filmstrip, delete modal)
        const gal_hdr_h: u16 = @min(h, 68);
        lo.gal_header = lo.root.splitTop(gal_hdr_h).top;
        if (gal_hdr_h >= 68) {
            const gside_w: u16 = @min(@as(u16, 220), w / 3);
            const sg_l = lo.gal_header.splitLeft(gside_w);
            const sg_r = sg_l.rest.splitRight(gside_w);
            lo.gal_back_hit = sg_l.left;
            lo.gal_delete_hit = sg_r.right;

            const g_pad: u16 = 16;
            const pill_h: u16 = 40;
            const pill_y: u16 = lo.gal_header.y +| (lo.gal_header.h -| pill_h) / 2;
            const back_w: u16 = @min(@as(u16, 164), lo.gal_back_hit.w -| g_pad);
            const del_w: u16 = @min(@as(u16, 168), lo.gal_delete_hit.w -| g_pad);
            if (w >= 360 and back_w >= 72) {
                lo.gal_back_pill = Rect.init(g_pad, pill_y, back_w, pill_h);
            }
            if (w >= 240 and del_w >= 72) {
                lo.gal_delete_pill = Rect.init(w -| g_pad -| del_w, pill_y, del_w, pill_h);
            }
            const title_l: u16 = if (!lo.gal_back_pill.isEmpty()) lo.gal_back_pill.right() +| 8 else g_pad;
            const title_r: u16 = if (!lo.gal_delete_pill.isEmpty()) lo.gal_delete_pill.x -| 8 else w -| g_pad;
            if (title_r > title_l + 60) {
                lo.gal_title = Rect.init(title_l, lo.gal_header.y, title_r - title_l, lo.gal_header.h);
            }
        }

        // Dedicated anchored bottom filmstrip rail (keeps y=1230 inside gal_thumbs[0] on 1072x1408)
        if (h >= 380 and w >= 200) {
            const rail_h: u16 = if (compact) 132 else 204;
            const rail_y: u16 = h -| rail_h;
            lo.gal_strip_rail = Rect.init(0, rail_y, w, rail_h);
            const thumb_h: u16 = if (compact) 96 else 128;
            const strip_y: u16 = rail_y +| 18;
            if (strip_y +| thumb_h <= h) {
                lo.gal_strip = Rect.init(32, strip_y, w -| 64, thumb_h);
                const max_vis: usize = @min(max_visible_thumbs, @as(usize, (w -| 48) / 156));
                lo.gal_thumb_count = max_vis;
                for (0..max_vis) |idx| {
                    const tx: u16 = 32 +| @as(u16, @intCast(idx)) *| 156;
                    if (tx +| 140 <= w -| 16) {
                        lo.gal_thumbs[idx] = Rect.init(tx, strip_y, 140, thumb_h);
                    }
                }
            }
        }

        const photo_pad_x: u16 = if (compact) 20 else 32;
        const photo_top: u16 = lo.gal_header.bottom() +| 20;
        const photo_bot: u16 = if (!lo.gal_strip_rail.isEmpty()) lo.gal_strip_rail.y -| 20 else h -| 24;
        if (w > photo_pad_x * 2 + 80 and photo_bot > photo_top + 120) {
            lo.gal_photo_card = Rect.init(photo_pad_x, photo_top, w -| photo_pad_x * 2, photo_bot - photo_top);
        }

        // Centered delete confirmation modal (exact 620x220 on 1072x1408, scales cleanly on 480x800)
        if (w >= 160 and h >= 160) {
            const mw: u16 = @min(@as(u16, 620), w -| 64);
            const mh: u16 = @min(@as(u16, 220), h -| 40);
            const mx: u16 = (w -| mw) / 2;
            const my: u16 = (h -| mh) / 2;
            lo.gal_modal = Rect.init(mx, my, mw, mh);
            if (mw >= 280 and mh >= 180) {
                const btn_pad: u16 = if (mw >= 480) 40 else 24;
                const btn_gap: u16 = 24;
                const btn_w: u16 = @min(@as(u16, 200), (mw -| btn_pad * 2 -| btn_gap) / 2);
                const btn_y: u16 = my +| (mh -| 92);
                lo.gal_modal_cancel = Rect.init(mx +| btn_pad, btn_y, btn_w, 56);
                lo.gal_modal_confirm = Rect.init((mx +| mw) -| btn_pad -| btn_w, btn_y, btn_w, 56);
            }
        }

        return lo;
    }

    /// Computes the clamped focus reticle box and AF status pill rect for the given ROI %.
    pub fn focusReticle(self: *const Layout, x_pct: u8, y_pct: u8) struct { box: Rect, pill: Rect } {
        const vf = self.viewfinder;
        if (vf.w < 32 or vf.h < 32) return .{ .box = .{}, .pill = .{} };
        const box_s: u16 = @min(@as(u16, 136), @min(vf.w, vf.h));
        const ax: u32 = @min(x_pct, 100);
        const ay: u32 = @min(y_pct, 100);
        const cx: u16 = vf.x +| @as(u16, @intCast((ax * vf.w) / 100));
        const cy: u16 = vf.y +| @as(u16, @intCast((ay * vf.h) / 100));
        const rx: u16 = std.math.clamp(cx -| (box_s / 2), vf.x, vf.x +| (vf.w -| box_s));
        const ry: u16 = std.math.clamp(cy -| (box_s / 2), vf.y, vf.y +| (vf.h -| box_s));
        const box = Rect.init(rx, ry, box_s, box_s);

        const pill_w: u16 = @min(@as(u16, 152), vf.w);
        const pill_h: u16 = 34;
        if (vf.w < pill_w + 16) return .{ .box = box, .pill = .{} };
        const pill_x: u16 = std.math.clamp(
            (rx +| box_s / 2) -| (pill_w / 2),
            vf.x +| 8,
            vf.right() -| pill_w -| 8,
        );
        const can_below = ry +| box_s +| pill_h +| 18 <= vf.bottom();
        const can_above = ry >= vf.y +| pill_h +| 18;
        if (!can_below and !can_above) return .{ .box = box, .pill = .{} };
        const pill_y: u16 = if (can_below) ry +| box_s +| 14 else ry -| (pill_h +| 14);
        return .{ .box = box, .pill = Rect.init(pill_x, pill_y, pill_w, pill_h) };
    }
};

fn expectInside(outer: Rect, inner: Rect) !void {
    if (inner.isEmpty()) return;
    try std.testing.expect(inner.x >= outer.x);
    try std.testing.expect(inner.y >= outer.y);
    try std.testing.expect(inner.right() <= outer.right());
    try std.testing.expect(inner.bottom() <= outer.bottom());
}

fn expectDisjointGroup(rects: []const Rect) !void {
    for (rects, 0..) |a, i| {
        if (a.isEmpty()) continue;
        for (rects[i + 1 ..]) |b| {
            if (b.isEmpty()) continue;
            try std.testing.expect(a.intersect(b).isEmpty());
        }
    }
}

test "camera Layout.compute(1072, 1408) and (480, 800) have zero sibling overlaps and zero OOB" {
    const viewports = [_]struct { w: u16, h: u16, theme: *const Theme }{
        .{ .w = 1072, .h = 1408, .theme = &Theme.epaper_light },
        .{ .w = 480, .h = 800, .theme = &Theme.epaper_light },
    };

    for (viewports) |vp| {
        const lo = Layout.compute(vp.w, vp.h, vp.theme);
        const root = lo.root;

        // Primary vertical stack is disjoint and inside root.
        try expectDisjointGroup(&.{ lo.hud_bar, lo.viewfinder, lo.filter_bar, lo.deck_bar });
        for ([_]Rect{ lo.hud_bar, lo.viewfinder, lo.filter_bar, lo.deck_bar }) |r| {
            try std.testing.expect(!r.isEmpty());
            try expectInside(root, r);
        }

        // HUD hitboxes and visual widgets are disjoint and inside hud_bar.
        try expectDisjointGroup(&.{ lo.hud_home_hit, lo.hud_preview_hit, lo.hud_ev_hit });
        try expectDisjointGroup(&.{ lo.hud_mark, lo.hud_preview_pill, lo.hud_exposure, lo.hud_ev_pill });
        for ([_]Rect{ lo.hud_mark, lo.hud_preview_pill, lo.hud_exposure, lo.hud_ev_pill }) |r| {
            try expectInside(lo.hud_bar, r);
        }

        // Viewfinder overlays are disjoint and inside viewfinder.
        try expectDisjointGroup(&.{ lo.vf_notice, lo.vf_histogram, lo.vf_ev_scale, lo.vf_spec_badge });
        for ([_]Rect{ lo.vf_frame, lo.vf_safe, lo.vf_notice, lo.vf_histogram, lo.vf_ev_scale, lo.vf_spec_badge }) |r| {
            try expectInside(lo.viewfinder, r);
        }

        // All 4 monochrome filter pills are non-empty, disjoint, and inside filter_bar.
        try expectDisjointGroup(&lo.filter_pills);
        for (lo.filter_pills) |p| {
            try std.testing.expect(!p.isEmpty());
            try expectInside(lo.filter_bar, p);
        }

        // Shutter deck hitboxes and visual cards are disjoint and inside deck_bar.
        try expectDisjointGroup(&.{ lo.deck_gallery_hit, lo.deck_shutter_hit, lo.deck_flash_hit });
        try expectDisjointGroup(&.{ lo.deck_gallery_card, lo.deck_shutter_ring, lo.deck_flash_card });
        for ([_]Rect{ lo.deck_gallery_card, lo.deck_shutter_ring, lo.deck_flash_card }) |r| {
            try std.testing.expect(!r.isEmpty());
            try expectInside(lo.deck_bar, r);
        }

        // Gallery chrome, photo card, filmstrip rail/thumbs, and modal buttons are disjoint & in-bounds.
        try expectDisjointGroup(&.{ lo.gal_header, lo.gal_photo_card, lo.gal_strip_rail });
        try expectInside(lo.gal_strip_rail, lo.gal_strip);
        try expectDisjointGroup(&.{ lo.gal_back_pill, lo.gal_title, lo.gal_delete_pill });
        try expectDisjointGroup(lo.gal_thumbs[0..lo.gal_thumb_count]);
        try expectDisjointGroup(&.{ lo.gal_modal_cancel, lo.gal_modal_confirm });
        try expectInside(lo.gal_modal, lo.gal_modal_cancel);
        try expectInside(lo.gal_modal, lo.gal_modal_confirm);
        try std.testing.expect(lo.gal_thumb_count >= 2);
    }
}
