//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth responsive geometry (`Layout.compute`) shared by both
//! `src/apps/camera/render.zig` / `render_gallery.zig` and `interaction.zig`.
//! Scales cleanly from `1072x1408` E-Paper down to `480x800` compact and
//! narrow fault-injection canvases without overlapping siblings or OOB rects.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

pub const Rect = ui_gfx.Rect;
pub const Theme = ui_gfx.Theme;

pub const max_visible_thumbs: usize = 6;
pub const filter_pill_count: usize = 5;
pub const gal_tool_count: usize = 6;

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
    vf_toggle_hist: Rect = .{},
    vf_toggle_grid: Rect = .{},
    vf_toggle_timer: Rect = .{},
    vf_ev_scale: Rect = .{},
    vf_zoom_pill: Rect = .{},
    vf_spec_badge: Rect = .{},
    vf_standby_wake_btn: Rect = .{},

    // Monochrome filter pill strip (5 optical filters: STD, HI-CON, YELLOW, RED, DOC)
    filter_pills: [filter_pill_count]Rect = @splat(.{}),
    filter_tooltip: Rect = .{},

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
    gal_prev_btn: Rect = .{},
    gal_next_btn: Rect = .{},
    gal_retry_btn: Rect = .{},
    gal_toolbar: Rect = .{},
    gal_tool_pills: [gal_tool_count]Rect = @splat(.{}),
    gal_strip_rail: Rect = .{},
    gal_strip_prev: Rect = .{},
    gal_strip_next: Rect = .{},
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
        const filter_h: u16 = if (h >= 340) 76 else 0;

        const s_hud = lo.root.splitTop(hud_h);
        lo.hud_bar = s_hud.top;
        const s_deck = s_hud.rest.splitBottom(deck_h);
        lo.deck_bar = s_deck.bottom;
        const s_flt = s_deck.rest.splitBottom(filter_h);
        lo.filter_bar = s_flt.bottom;
        lo.viewfinder = s_flt.rest;

        // 2. Top exposure HUD hitboxes & non-overlapping visual slots
        // Keep hud_preview_hit strictly scoped to the interactive preview pill (separate from read-only telemetry).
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
            if (home_w >= 64) {
                lo.hud_mark = Rect.init(hud_pad, pill_y, home_w, pill_h);
            }

            const after_mark = s_home.rest.insetXY(4, 0);
            const prev_pw: u16 = if (compact) @min(@as(u16, 116), after_mark.w) else @min(@as(u16, 136), after_mark.w);
            if (w >= 380 and prev_pw >= 72) {
                const s_prev = after_mark.splitLeft(prev_pw);
                lo.hud_preview_pill = Rect.init(s_prev.left.x, pill_y, s_prev.left.w, pill_h);
                lo.hud_preview_hit = Rect.init(s_prev.left.x, lo.hud_bar.y, s_prev.left.w, lo.hud_bar.h);
                const after_prev = s_prev.rest.insetXY(8, 0);
                if (w >= 480 and after_prev.w >= 110) {
                    lo.hud_exposure = after_prev;
                }
            }
        }

        // 3. Viewfinder overlay geometry (non-overlapping inside framing ticks)
        if (lo.viewfinder.w >= 32 and lo.viewfinder.h >= 32) {
            const tick_ins: u16 = if (lo.viewfinder.w >= 320 and lo.viewfinder.h >= 240) 14 else 8;
            lo.vf_frame = lo.viewfinder.inset(tick_ins);
            const safe_x: u16 = if (compact) 24 else 44;
            const safe_y: u16 = if (compact) 24 else 44;
            lo.vf_safe = lo.viewfinder.insetXY(safe_x, safe_y);

            // Top row inside vf_safe: Notice banner (top-left), Toggle pills (below notice), Histogram (top-right)
            const hist_w: u16 = if (lo.vf_safe.w >= 420) 224 else if (lo.vf_safe.w >= 260) 172 else 0;
            const hist_h: u16 = if (hist_w > 0 and lo.vf_safe.h >= 220) 114 else 0;
            if (hist_w > 0 and hist_h > 0) {
                const s_top = lo.vf_safe.splitTop(hist_h);
                const s_hr = s_top.top.splitRight(hist_w);
                lo.vf_histogram = s_hr.right;
                const left_col = s_hr.rest.splitRight(@min(@as(u16, 12), s_hr.rest.w)).rest;
                const notice_slot = left_col.splitTop(44).top;
                if (notice_slot.w >= 96) lo.vf_notice = notice_slot;

                // Compact interactive toggle pills: HIST / GRID / TMR
                if (left_col.w >= 180 and left_col.h >= 94) {
                    const t_gap: u16 = if (compact) 6 else 10;
                    const t_w: u16 = @min(@as(u16, if (compact) 72 else 96), (left_col.w -| t_gap * 2) / 3);
                    if (t_w >= 52) {
                        const row_t = Rect.init(left_col.x, left_col.y +| 54, t_w * 3 + t_gap * 2, 36);
                        lo.vf_toggle_hist = row_t.gridCell(3, 1, 0, 0, t_gap, 0);
                        lo.vf_toggle_grid = row_t.gridCell(3, 1, 1, 0, t_gap, 0);
                        lo.vf_toggle_timer = row_t.gridCell(3, 1, 2, 0, t_gap, 0);
                    }
                }
            } else if (lo.vf_safe.w >= 96 and lo.vf_safe.h >= 64) {
                lo.vf_notice = lo.vf_safe.splitTop(48).top;
            }

            // Standby / Cooldown Wake/Retry button centered below standby subtitle
            if (lo.viewfinder.w >= 200 and lo.viewfinder.h >= 220) {
                const cy: u16 = lo.viewfinder.y +| (lo.viewfinder.h / 2);
                const bw: u16 = @min(@as(u16, 224), lo.viewfinder.w -| 48);
                const by: u16 = cy +| 72;
                if (by +| 44 <= lo.viewfinder.bottom() -| 64) {
                    lo.vf_standby_wake_btn = Rect.init(lo.viewfinder.x +| (lo.viewfinder.w -| bw) / 2, by, bw, 44);
                }
            }

            // Bottom row inside vf_safe: EV bias dial (left) + Zoom pill + Resolution picker pill (right)
            if (lo.vf_safe.h >= 200) {
                const bot_row = lo.vf_safe.splitBottom(44).bottom;
                const ev_w: u16 = if (lo.vf_safe.w >= 540) 300 else if (lo.vf_safe.w >= 360) 196 else 0;
                const spec_w: u16 = if (lo.vf_safe.w >= 540) 136 else if (lo.vf_safe.w >= 360) 104 else 0;
                const zoom_w: u16 = if (lo.vf_safe.w >= 540) 92 else if (lo.vf_safe.w >= 360) 76 else 0;
                if (ev_w > 0) {
                    const s_ev_b = bot_row.splitLeft(ev_w);
                    lo.vf_ev_scale = s_ev_b.left;
                    if (spec_w > 0 and s_ev_b.rest.w >= spec_w + 8) {
                        const s_spec = s_ev_b.rest.splitRight(spec_w);
                        const sr = s_spec.right;
                        lo.vf_spec_badge = Rect.init(sr.x, sr.y +| (sr.h -| 36), sr.w, 36);
                        if (zoom_w > 0 and s_spec.rest.w >= zoom_w + 16) {
                            const s_gap = s_spec.rest.splitRight(10);
                            const zr = s_gap.rest.splitRight(zoom_w).right;
                            lo.vf_zoom_pill = Rect.init(zr.x, zr.y +| (zr.h -| 36), zr.w, 36);
                        }
                    }
                }
            }
        }

        // 4. Monochrome filter strip (5 equal pills + subtle tooltip caption below)
        // On 1072x1408: pill 1 (HI-CON) covers x=254..434 (x=400), pill 3 (RED) covers x=638..818 (x=800), y=1204..1244 (y=1235).
        if (!lo.filter_bar.isEmpty() and w >= 160) {
            const gap: u16 = if (compact) 6 else 12;
            const max_pill_w: u16 = 180;
            const avail_w: u16 = w -| (if (compact) @as(u16, 24) else 72);
            const n_pills: u16 = @intCast(filter_pill_count);
            const pill_w: u16 = @min(max_pill_w, (avail_w -| gap * (n_pills - 1)) / n_pills);
            if (pill_w >= 24) {
                const total_w: u16 = pill_w * n_pills + gap * (n_pills - 1);
                const row_r = Rect.init((w -| total_w) / 2, lo.filter_bar.y +| 8, total_w, 40);
                for (0..filter_pill_count) |idx| {
                    lo.filter_pills[idx] = row_r.gridCell(filter_pill_count, 1, @intCast(idx), 0, gap, 0);
                }
                if (lo.filter_bar.h >= 68) {
                    lo.filter_tooltip = Rect.init(row_r.x, row_r.bottom() +| 4, row_r.w, lo.filter_bar.bottom() -| (row_r.bottom() +| 6));
                }
            }
        }

        // 5. Bottom circular shutter deck hitboxes & visual cards
        // Disable deck_flash_hit when deck_flash_card is hidden (w < 440) so invisible hitboxes never trigger.
        if (!lo.deck_bar.isEmpty()) {
            const side_hit_w: u16 = @min(@as(u16, 220), w / 3);
            const s_l = lo.deck_bar.splitLeft(side_hit_w);
            const s_r = s_l.rest.splitRight(side_hit_w);
            lo.deck_gallery_hit = s_l.left;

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
                lo.deck_flash_hit = s_r.right;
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

        // 6. Gallery screen geometry (header, main photo card, tools bar, sliding filmstrip, delete modal)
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

        // Dedicated anchored bottom filmstrip rail with `<` / `>` scroll arrows
        // On 1072x1408: gal_thumbs[0] = (60, 1222, 140, 128) keeping (100, 1230) centered inside thumb 0.
        if (h >= 380 and w >= 200) {
            const rail_h: u16 = if (compact) 132 else 204;
            const rail_y: u16 = h -| rail_h;
            lo.gal_strip_rail = Rect.init(0, rail_y, w, rail_h);
            const thumb_h: u16 = if (compact) 96 else 128;
            const strip_y: u16 = rail_y +| 18;
            if (strip_y +| thumb_h <= h) {
                const arrow_w: u16 = if (compact) 32 else 40;
                const edge_pad: u16 = if (compact) 8 else 12;
                lo.gal_strip_prev = Rect.init(edge_pad, strip_y, arrow_w, thumb_h);
                lo.gal_strip_next = Rect.init(w -| edge_pad -| arrow_w, strip_y, arrow_w, thumb_h);

                const inner_x: u16 = lo.gal_strip_prev.right() +| 8;
                const inner_r: u16 = lo.gal_strip_next.x -| 8;
                if (inner_r > inner_x + 40) {
                    const inner_w = inner_r - inner_x;
                    lo.gal_strip = Rect.init(inner_x, strip_y, inner_w, thumb_h);
                    const thumb_w: u16 = if (compact) 116 else 140;
                    const stride: u16 = if (compact) 124 else 152;
                    const max_vis: usize = @min(max_visible_thumbs, @as(usize, (inner_w +| (stride -| thumb_w)) / stride));
                    lo.gal_thumb_count = max_vis;
                    for (0..max_vis) |idx| {
                        const tx: u16 = inner_x +| @as(u16, @intCast(idx)) *| stride;
                        if (tx +| thumb_w <= inner_r) {
                            lo.gal_thumbs[idx] = Rect.init(tx, strip_y, thumb_w, thumb_h);
                        }
                    }
                }
            }
        }

        // Gallery review toolbar (Zoom, Rotate, WB, OCR, Rename, Note) right above filmstrip rail
        const photo_pad_x: u16 = if (compact) 20 else 32;
        const tool_h: u16 = if (h >= 500 and w >= 360 and !lo.gal_strip_rail.isEmpty()) 42 else 0;
        if (tool_h > 0) {
            const tool_y: u16 = lo.gal_strip_rail.y -| tool_h -| 10;
            if (tool_y > lo.gal_header.bottom() + 140) {
                lo.gal_toolbar = Rect.init(photo_pad_x, tool_y, w -| photo_pad_x * 2, tool_h);
                const tgap: u16 = if (compact) 6 else 10;
                for (0..gal_tool_count) |idx| {
                    lo.gal_tool_pills[idx] = lo.gal_toolbar.gridCell(gal_tool_count, 1, @intCast(idx), 0, tgap, 0);
                }
            }
        }

        const photo_top: u16 = lo.gal_header.bottom() +| 16;
        const photo_bot: u16 = if (!lo.gal_toolbar.isEmpty())
            lo.gal_toolbar.y -| 12
        else if (!lo.gal_strip_rail.isEmpty())
            lo.gal_strip_rail.y -| 16
        else
            h -| 24;
        if (w > photo_pad_x * 2 + 80 and photo_bot > photo_top + 120) {
            lo.gal_photo_card = Rect.init(photo_pad_x, photo_top, w -| photo_pad_x * 2, photo_bot - photo_top);
            const nav_w: u16 = if (compact) 40 else 48;
            const nav_h: u16 = 64;
            const nav_y: u16 = lo.gal_photo_card.y +| (lo.gal_photo_card.h -| 100) / 2;
            if (lo.gal_photo_card.w >= nav_w * 2 + 120 and nav_y +| nav_h <= lo.gal_photo_card.bottom() -| 90) {
                lo.gal_prev_btn = Rect.init(lo.gal_photo_card.x +| 24, nav_y, nav_w, nav_h);
                lo.gal_next_btn = Rect.init(lo.gal_photo_card.right() -| 24 -| nav_w, nav_y, nav_w, nav_h);
            }
            const rw: u16 = @min(@as(u16, 168), lo.gal_photo_card.w -| 80);
            const ry: u16 = lo.gal_photo_card.y +| (lo.gal_photo_card.h -| 90) / 2 +| 24;
            if (rw >= 96 and ry +| 44 <= lo.gal_photo_card.bottom() -| 90) {
                lo.gal_retry_btn = Rect.init(lo.gal_photo_card.x +| (lo.gal_photo_card.w -| rw) / 2, ry, rw, 44);
            }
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

        // HUD hitboxes and visual widgets are disjoint and inside hud_bar; preview hit excludes exposure telemetry.
        try expectDisjointGroup(&.{ lo.hud_home_hit, lo.hud_preview_hit, lo.hud_exposure, lo.hud_ev_hit });
        try expectDisjointGroup(&.{ lo.hud_mark, lo.hud_preview_pill, lo.hud_exposure, lo.hud_ev_pill });
        for ([_]Rect{ lo.hud_mark, lo.hud_preview_pill, lo.hud_exposure, lo.hud_ev_pill }) |r| {
            try expectInside(lo.hud_bar, r);
        }

        // Viewfinder overlays are disjoint and inside viewfinder.
        try expectDisjointGroup(&.{
            lo.vf_notice,
            lo.vf_histogram,
            lo.vf_toggle_hist,
            lo.vf_toggle_grid,
            lo.vf_toggle_timer,
            lo.vf_ev_scale,
            lo.vf_zoom_pill,
            lo.vf_spec_badge,
        });
        for ([_]Rect{
            lo.vf_frame,
            lo.vf_safe,
            lo.vf_notice,
            lo.vf_histogram,
            lo.vf_toggle_hist,
            lo.vf_toggle_grid,
            lo.vf_toggle_timer,
            lo.vf_ev_scale,
            lo.vf_zoom_pill,
            lo.vf_spec_badge,
            lo.vf_standby_wake_btn,
        }) |r| {
            try expectInside(lo.viewfinder, r);
        }

        // All 5 monochrome filter pills are non-empty, disjoint, and inside filter_bar.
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

        // Gallery chrome, photo card, toolbar, filmstrip rail/arrows/thumbs, and modal buttons are disjoint & in-bounds.
        try expectDisjointGroup(&.{ lo.gal_header, lo.gal_photo_card, lo.gal_toolbar, lo.gal_strip_rail });
        try expectInside(lo.gal_strip_rail, lo.gal_strip);
        try expectDisjointGroup(&.{ lo.gal_strip_prev, lo.gal_strip, lo.gal_strip_next });
        try expectDisjointGroup(&lo.gal_tool_pills);
        try expectDisjointGroup(&.{ lo.gal_back_pill, lo.gal_title, lo.gal_delete_pill });
        try expectDisjointGroup(lo.gal_thumbs[0..lo.gal_thumb_count]);
        try expectDisjointGroup(&.{ lo.gal_modal_cancel, lo.gal_modal_confirm });
        try expectInside(lo.gal_modal, lo.gal_modal_cancel);
        try expectInside(lo.gal_modal, lo.gal_modal_confirm);
        try std.testing.expect(lo.gal_thumb_count >= 2);
    }

    // RA8FW-2597: deck_flash_hit must be disabled when deck_flash_card is hidden (w < 440).
    const narrow = Layout.compute(400, 800, &Theme.epaper_light);
    try std.testing.expect(narrow.deck_flash_card.isEmpty());
    try std.testing.expect(narrow.deck_flash_hit.isEmpty());
}
