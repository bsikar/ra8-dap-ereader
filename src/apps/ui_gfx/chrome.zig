//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Consistent E-Ink UI chrome components rendering crisply in
//! `Theme.epaper_light` with single-source geometry.

const std = @import("std");
const root = @import("root.zig");
const surface = @import("surface.zig");
const theme_mod = @import("theme.zig");
const font = @import("font.zig");
const prim = @import("primitives.zig");
const icons = @import("icons.zig");

pub const RenderCtx = root.RenderCtx;
pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;
pub const Theme = theme_mod.Theme;
pub const FontRole = theme_mod.FontRole;
pub const IconKind = icons.IconKind;

pub const min_touch_compact_px: u16 = 44;
pub const min_touch_standard_px: u16 = 56;
pub const min_touch_full_px: u16 = 72;
pub const min_touch_large_px: u16 = 96;

/// Expands a control's interactive hitbox symmetrically outward to at least `min_px`
/// along both axes while clamping safely within `[0, bounds_w) x [0, bounds_h)`.
pub fn expandTouchHitbox(r: Rect, min_px: u16, bounds_w: u16, bounds_h: u16) Rect {
    if (r.isEmpty()) return .{};
    const target_w: u16 = @min(@max(r.w, min_px), bounds_w);
    const target_h: u16 = @min(@max(r.h, min_px), bounds_h);
    const dw: u16 = target_w -| r.w;
    const dh: u16 = target_h -| r.h;
    var x: u16 = r.x -| (dw / 2);
    var y: u16 = r.y -| (dh / 2);
    if (x +| target_w > bounds_w) x = bounds_w -| target_w;
    if (y +| target_h > bounds_h) y = bounds_h -| target_h;
    return Rect.init(x, y, target_w, target_h);
}

pub const StepperRects = struct {
    minus: Rect = .{},
    plus: Rect = .{},
};

fn drawOutlinePill(ctx: RenderCtx, r: Rect, role: FontRole, label: []const u8, filled: bool, bg_surface: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    const fill_c = if (filled) th.accent else bg_surface;
    const fg_c = if (filled) th.accent_fg else th.ink;
    prim.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (!filled) prim.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
    const spec = ctx.fontSpec(role);
    font.drawTextAlignedPx(ctx.surf, spec.px_height, spec.bold, r.insetXY(8, 0), label, .center, fg_c, fill_c);
}

/// Draws a standardized cross-app Back / Home navigation pill (`h=40`, true semicircular endcaps,
/// `.caption` label) so every app header shares identical visual rhythm.
pub fn drawBackPill(ctx: RenderCtx, rect: Rect, label: []const u8) void {
    const br = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (br.w < 24 or br.h < 20) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, br.h / 2);
    prim.fillRoundedRect(ctx.surf, br, rad, th.bg);
    prim.strokeRoundedRect(ctx.surf, br, rad, 2, th.border_strong);
    const icon_sz: u16 = @min(@max(br.h -| 20, 14), 22);
    const iy: u16 = br.y +| (br.h -| icon_sz) / 2;
    if (br.w >= 76 and label.len > 0) {
        const ix: u16 = br.x +| 12;
        icons.drawIcon(ctx.surf, .back, ix, iy, icon_sz, th.ink, th.bg);
        const lbl_x = ix +| icon_sz +| 4;
        const lbl_r = Rect.init(lbl_x, br.y, br.right() -| (lbl_x +| 8), br.h);
        const spec = ctx.fontSpec(.caption);
        font.drawTextAlignedPx(ctx.surf, spec.px_height, spec.bold, lbl_r, label, .center, th.ink, th.bg);
    } else {
        const ix: u16 = br.x +| (br.w -| icon_sz) / 2;
        icons.drawIcon(ctx.surf, .back, ix, iy, icon_sz, th.ink, th.bg);
    }
}

/// Draws a standard top navigation bar with optional left back pill, title, and right action pill.
pub fn drawTopBar(
    ctx: RenderCtx,
    title: []const u8,
    back_rect: ?Rect,
    right_label: ?[]const u8,
    right_rect: ?Rect,
) void {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w == 0 or h == 0) return;

    const th = ctx.theme;
    var bar_h: u16 = @min(@as(u16, 68), h);
    if (back_rect) |br| {
        if (!br.isEmpty()) bar_h = @min(@max(bar_h, br.bottom() +| 12), h);
    }
    if (right_rect) |rr| {
        if (!rr.isEmpty()) bar_h = @min(@max(bar_h, rr.bottom() +| 12), h);
    }

    ctx.surf.fillRect(Rect.init(0, 0, w, bar_h), th.surface);
    if (bar_h >= 2) ctx.surf.hline(0, bar_h - 1, w, th.border_strong);

    const pad: u16 = @min(th.pad_screen, 24);
    var title_x0: u16 = pad;
    var title_x1: u16 = w -| pad;

    if (back_rect) |br_raw| {
        const br = br_raw.clamp(w, bar_h);
        if (br.w >= 24 and br.h >= 20) {
            drawBackPill(ctx, br, "Back");
            title_x0 = @max(title_x0, br.right() +| 16);
        }
    }

    if (right_rect) |rr_raw| {
        const rr = rr_raw.clamp(w, bar_h);
        if (right_label) |lbl| {
            if (lbl.len > 0 and rr.w >= 24 and rr.h >= 20) {
                const body_sp = ctx.fontSpec(.body);
                const role: FontRole = if (rr.h >= 40 and font.measureTextPx(body_sp.px_height, body_sp.bold, lbl) +| 20 <= rr.w) .body else .caption;
                drawOutlinePill(ctx, rr, role, lbl, false, th.bg);
                title_x1 = @min(title_x1, rr.x -| 16);
            }
        }
    }

    if (title.len > 0 and title_x1 > title_x0 + 8) {
        const title_r = Rect.init(title_x0, 4, title_x1 - title_x0, bar_h -| 8);
        const head_sp = ctx.fontSpec(.heading);
        const heading_fits = bar_h >= 56 and font.lineHeightPx(head_sp.px_height) <= title_r.h;
        const title_sp = if (heading_fits) head_sp else ctx.fontSpec(.body);
        font.drawTextAlignedPx(ctx.surf, title_sp.px_height, title_sp.bold, title_r, title, .left, th.ink, th.surface);
    }
}

/// Computes the usable body content rectangle inside a modal frame drawn by `drawModalFrame`.
pub fn modalContentRect(rect: Rect, has_subtitle: bool) Rect {
    if (rect.w < 40 or rect.h < 64) return .{};
    const header_h: u16 = if (has_subtitle) 96 else 68;
    if (rect.h <= header_h + 16) return .{};
    return Rect.init(
        rect.x +| 20,
        rect.y +| header_h +| 12,
        rect.w -| 40,
        rect.h -| (header_h +| 28),
    );
}

/// Draws a dimmed modal scrim across the viewport, an elevated rounded card at `rect`,
/// and a titled header with an optional subtitle and separator rule.
pub fn drawModalFrame(ctx: RenderCtx, rect: Rect, title: []const u8, subtitle: ?[]const u8) void {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    const r = rect.clamp(w, h);
    if (r.w < 40 or r.h < 48) return;

    const th = ctx.theme;
    if (!th.no_dither) {
        prim.fillRectSoftTint(ctx.surf, Rect.init(0, 0, w, h), th.isDark());
    }

    const rad = @min(th.radius_card, @min(r.w / 4, r.h / 4));
    prim.drawCardElevated(ctx.surf, r, rad, th.bg, th.border_strong, if (th.no_dither) 0 else th.card_elevation);
    prim.strokeRoundedRect(ctx.surf, r, rad, @max(th.border_width, 2), th.border_strong);

    const pad_x: u16 = @min(20, r.w / 6);
    const inner_w = r.w -| (pad_x * 2);
    const has_sub = if (subtitle) |s| s.len > 0 else false;
    const title_role: FontRole = if (r.h >= 120 and r.w >= 260) .heading else .body;
    const title_sp = ctx.fontSpec(title_role);
    const title_h: u16 = @min(font.lineHeightPx(title_sp.px_height) +| 4, @max(@as(u16, 40), ctx.scalePx(40)));
    const title_r = Rect.init(r.x +| pad_x, r.y +| 16, inner_w, title_h);
    if (title.len > 0) {
        font.drawTextAlignedPx(ctx.surf, title_sp.px_height, title_sp.bold, title_r, title, .left, th.ink, th.bg);
    }

    var rule_y: u16 = r.y +| (if (has_sub) @as(u16, 94) else 66);
    if (subtitle) |sub| {
        if (sub.len > 0) {
            const sub_y = title_r.bottom() +| 4;
            const sub_sp = ctx.fontSpec(.caption);
            const sub_r = Rect.init(r.x +| pad_x, sub_y, inner_w, @max(@as(u16, 24), font.lineHeightPx(sub_sp.px_height) +| 4));
            font.drawTextAlignedPx(ctx.surf, sub_sp.px_height, sub_sp.bold, sub_r, sub, .left, th.muted, th.bg);
            rule_y = @max(rule_y, sub_r.bottom() +| 10);
        }
    } else {
        rule_y = @max(title_r.bottom() +| 10, @min(rule_y, r.bottom() -| 8));
    }

    if (rule_y + 2 < r.bottom() and inner_w > 0) {
        prim.drawRule(ctx.surf, r.x +| pad_x, rule_y, inner_w, th.border, false);
    }
}

/// Draws a high-visibility monochrome E-Ink danger badge (inverted solid pill + warning triangle)
/// so destructive actions and critical alerts remain unmistakable without color.
pub fn drawDangerBadge(ctx: RenderCtx, rect: Rect, label: []const u8) void {
    const r = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (r.w < 32 or r.h < 22) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    prim.fillRoundedRect(ctx.surf, r, rad, th.accent);
    prim.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
    const icon_sz: u16 = @min(@max(r.h -| 14, 14), 22);
    const ix = r.x +| 10;
    const iy = r.y +| (r.h -| icon_sz) / 2;
    icons.drawIcon(ctx.surf, .warning, ix, iy, icon_sz, th.accent_fg, th.accent);
    const lx = ix +| icon_sz +| 6;
    if (label.len > 0 and lx + 8 < r.right()) {
        const lbl_r = Rect.init(lx, r.y, r.right() -| (lx +| 8), r.h);
        const sp = ctx.fontSpec(.caption);
        font.drawTextAlignedPx(ctx.surf, sp.px_height, true, lbl_r, label, .center, th.accent_fg, th.accent);
    }
}

/// Draws a double-stroked monochrome danger callout banner with an inverted warning badge header.
pub fn drawDangerBanner(ctx: RenderCtx, rect: Rect, title: []const u8, body: []const u8) void {
    const r = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (r.w < 64 or r.h < 44) return;
    const th = ctx.theme;
    const rad = @min(th.radius_card, r.h / 3);
    prim.fillRoundedRect(ctx.surf, r, rad, th.bg);
    prim.strokeRoundedRect(ctx.surf, r, rad, 3, th.border_strong);
    if (r.w > 14 and r.h > 14) {
        prim.strokeRoundedRect(ctx.surf, r.inset(5), @min(rad -| 3, r.h / 4), 1, th.border_strong);
    }
    const icon_sz: u16 = @min(@as(u16, 26), r.h -| 18);
    const ix = r.x +| 16;
    const iy = r.y +| 14;
    icons.drawIcon(ctx.surf, .warning, ix, iy, icon_sz, th.ink, th.bg);
    const tx = ix +| icon_sz +| 10;
    const tw = r.right() -| (tx +| 16);
    if (title.len > 0 and tw > 16) {
        const sp = ctx.fontSpec(.body);
        font.drawTextAlignedPx(ctx.surf, sp.px_height, true, Rect.init(tx, r.y +| 10, tw, 30), title, .left, th.ink, th.bg);
    }
    if (body.len > 0 and tw > 16 and r.h >= 64) {
        const csp = ctx.fontSpec(.caption);
        _ = font.drawTextWrappedPx(ctx.surf, csp.px_height, false, Rect.init(tx, r.y +| 42, tw, r.h -| 50), body, .left, th.ink_soft, th.bg, 4);
    }
}

/// Draws a destructive-action modal frame with double-stroke border and inverted danger header bar.
pub fn drawDangerModalFrame(ctx: RenderCtx, rect: Rect, title: []const u8, subtitle: ?[]const u8) void {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    const r = rect.clamp(w, h);
    if (r.w < 48 or r.h < 64) return;
    const th = ctx.theme;
    if (!th.no_dither) {
        prim.fillRectSoftTint(ctx.surf, Rect.init(0, 0, w, h), th.isDark());
    }
    const rad = @min(th.radius_card, @min(r.w / 4, r.h / 4));
    prim.fillRoundedRect(ctx.surf, r, rad, th.bg);
    prim.strokeRoundedRect(ctx.surf, r, rad, 3, th.border_strong);
    if (r.w > 16 and r.h > 16) {
        prim.strokeRoundedRect(ctx.surf, r.inset(5), @min(rad -| 3, r.h / 4), 1, th.border_strong);
    }
    const hdr_h: u16 = @min(@as(u16, 56), r.h / 2);
    const hdr = Rect.init(r.x +| 8, r.y +| 8, r.w -| 16, hdr_h);
    prim.fillRoundedRect(ctx.surf, hdr, @min(rad -| 4, hdr_h / 2), th.accent);
    const icon_sz: u16 = @min(@as(u16, 26), hdr.h -| 12);
    icons.drawIcon(ctx.surf, .warning, hdr.x +| 14, hdr.y +| (hdr.h -| icon_sz) / 2, icon_sz, th.accent_fg, th.accent);
    const tx = hdr.x +| 14 +| icon_sz +| 10;
    if (title.len > 0 and tx + 10 < hdr.right()) {
        const sp = ctx.fontSpec(.body);
        font.drawTextAlignedPx(ctx.surf, sp.px_height, true, Rect.init(tx, hdr.y, hdr.right() -| (tx +| 10), hdr.h), title, .left, th.accent_fg, th.accent);
    }
    if (subtitle) |sub| {
        if (sub.len > 0 and hdr.bottom() + 26 < r.bottom()) {
            const sub_sp = ctx.fontSpec(.caption);
            font.drawTextAlignedPx(ctx.surf, sub_sp.px_height, false, Rect.init(r.x +| 18, hdr.bottom() +| 8, r.w -| 36, 26), sub, .left, th.ink_soft, th.bg);
        }
    }
}

/// Draws a rounded E-Ink toast banner (`inverted = true` for high-emphasis dark/light inversion).
pub fn drawToast(ctx: RenderCtx, rect: Rect, text: []const u8, inverted: bool) void {
    const r = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (r.w < 24 or r.h < 20) return;

    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    const fill_c = if (inverted) th.accent else th.surface;
    const fg_c = if (inverted) th.accent_fg else th.ink;

    if (th.card_elevation > 0 and !inverted) {
        prim.drawCardElevated(ctx.surf, r, rad, fill_c, th.border_strong, 1);
    } else {
        prim.fillRoundedRect(ctx.surf, r, rad, fill_c);
    }
    prim.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);

    if (text.len > 0) {
        const text_r = r.insetXY(16, 2);
        const body_sp = ctx.fontSpec(.body);
        const body_fits = r.h >= 40 and font.measureTextPx(body_sp.px_height, body_sp.bold, text) <= text_r.w;
        const toast_sp = if (body_fits) body_sp else ctx.fontSpec(.caption);
        font.drawTextAlignedPx(ctx.surf, toast_sp.px_height, toast_sp.bold, text_r, text, .center, fg_c, fill_c);
    }
}

/// Computes a balanced default centered action pill rectangle for `drawEmptyState`.
pub fn emptyStateActionRect(rect: Rect) Rect {
    if (rect.w < 120 or rect.h < 120) return .{};
    const btn_w: u16 = @min(@max(rect.w / 3, 180), @min(rect.w -| 32, 320));
    const btn_h: u16 = if (rect.h >= 260) 56 else 44;
    const bx: u16 = rect.x +| (rect.w -| btn_w) / 2;
    const by: u16 = rect.bottom() -| (btn_h +| @min(rect.h / 8, 48));
    return Rect.init(bx, by, btn_w, btn_h);
}

/// Draws a centered E-Ink empty state with icon medallion, title, optional subtitle,
/// and optional primary action pill at `action_rect`.
pub fn drawEmptyState(
    ctx: RenderCtx,
    rect: Rect,
    icon: IconKind,
    title: []const u8,
    subtitle: ?[]const u8,
    action_label: ?[]const u8,
    action_rect: ?Rect,
) void {
    const r = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (r.w < 80 or r.h < 80) return;

    const th = ctx.theme;
    const compact = r.h < 240 or r.w < 320;
    const has_action = blk: {
        if (action_label) |lbl| {
            if (action_rect) |ar| {
                break :blk lbl.len > 0 and !ar.isEmpty();
            }
        }
        break :blk false;
    };

    const content_bottom: u16 = if (has_action) @min(r.bottom(), action_rect.?.y -| 16) else r.bottom();
    const content_h: u16 = content_bottom -| r.y;
    const badge_r: i32 = if (compact) 24 else 38;
    const icon_sz: u16 = if (compact) 28 else 40;
    const title_role: FontRole = if (compact) .body else .heading;
    const sub_role: FontRole = if (compact) .caption else .body;
    const title_sp = ctx.fontSpec(title_role);
    const sub_sp = ctx.fontSpec(sub_role);
    const title_h: u16 = font.lineHeightPx(title_sp.px_height) +| 4;
    const sub_h: u16 = if (subtitle != null and subtitle.?.len > 0) font.lineHeightPx(sub_sp.px_height) *| 2 +| 12 else 0;
    const block_h: u16 = @as(u16, @intCast(badge_r * 2)) +| 18 +| title_h +| (if (sub_h > 0) sub_h +| 10 else 0);

    const start_y: u16 = r.y +| (content_h -| block_h) / 2;
    const cx: i32 = @as(i32, r.x) + @as(i32, r.w / 2);
    const cy: i32 = @as(i32, start_y) + badge_r;

    prim.fillCircleAA(ctx.surf, cx, cy, badge_r, th.surface, th.bg);
    prim.strokeCircleAA(ctx.surf, cx, cy, badge_r, 2, th.border_strong, th.bg);
    icons.drawIcon(
        ctx.surf,
        icon,
        @intCast(@max(cx - @as(i32, icon_sz / 2), 0)),
        @intCast(@max(cy - @as(i32, icon_sz / 2), 0)),
        icon_sz,
        th.ink,
        th.surface,
    );

    const pad_x: u16 = @min(24, r.w / 10);
    const text_w: u16 = @min(r.w -| (pad_x * 2), 560);
    const text_x: u16 = r.x +| (r.w -| text_w) / 2;
    const title_y: u16 = start_y +| @as(u16, @intCast(badge_r * 2)) +| 18;
    if (title.len > 0 and title_y < content_bottom) {
        const title_r = Rect.init(text_x, title_y, text_w, @min(title_h, content_bottom - title_y));
        font.drawTextAlignedPx(ctx.surf, title_sp.px_height, title_sp.bold, title_r, title, .center, th.ink, th.bg);
    }

    if (subtitle) |sub| {
        const sub_y = title_y +| title_h +| 10;
        if (sub.len > 0 and sub_y < content_bottom) {
            const sub_r = Rect.init(text_x, sub_y, text_w, content_bottom - sub_y);
            _ = font.drawTextWrappedPx(ctx.surf, sub_sp.px_height, sub_sp.bold, sub_r, sub, .center, th.muted, th.bg, 6);
        }
    }

    if (has_action) {
        const ar = action_rect.?.clamp(ctx.surf.width(), ctx.surf.height());
        const lbl = action_label.?;
        const bsp = ctx.fontSpec(.body);
        const btn_role: FontRole = if (ar.h >= 44 and font.measureTextPx(bsp.px_height, bsp.bold, lbl) +| 24 <= ar.w) .body else .caption;
        drawOutlinePill(ctx, ar, btn_role, lbl, true, th.bg);
    }
}

/// Computes single-source segment rectangles for `drawSegmentedPills`.
/// Returns the number of rectangles written into `out_rects`.
pub fn segmentedPillRects(rect: Rect, count: usize, out_rects: []Rect) usize {
    if (count == 0 or rect.w < 16 or rect.h < 16) return 0;
    const inner = rect.inset(4);
    if (inner.isEmpty()) return 0;

    const gap: u16 = if (count > 1 and inner.w >= count * 28) 4 else 0;
    const total_gap: u16 = gap *| @as(u16, @intCast(count - 1));
    const usable_w: u16 = inner.w -| total_gap;
    const base_w: u16 = usable_w / @as(u16, @intCast(count));
    const rem: usize = usable_w % count;

    var cur_x: u16 = inner.x;
    var written: usize = 0;
    for (0..count) |i| {
        const seg_w: u16 = base_w +| (if (i < rem) @as(u16, 1) else 0);
        if (i < out_rects.len) {
            out_rects[i] = Rect.init(cur_x, inner.y, seg_w, inner.h);
            written += 1;
        }
        cur_x = cur_x +| seg_w +| gap;
    }
    return written;
}

/// Draws a horizontal segmented pill bar and optionally writes each segment's exact hit-test rect into `out_rects`.
pub fn drawSegmentedPills(
    ctx: RenderCtx,
    rect: Rect,
    labels: []const []const u8,
    selected_idx: usize,
    out_rects: ?[]Rect,
) void {
    const r = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (labels.len == 0 or r.w < 16 or r.h < 20) return;

    const th = ctx.theme;
    const outer_rad = @min(th.radius_pill, r.h / 2);
    prim.fillRoundedRect(ctx.surf, r, outer_rad, th.surface);
    prim.strokeRoundedRect(ctx.surf, r, outer_rad, 2, th.border_strong);

    const inner = r.inset(4);
    if (inner.isEmpty()) return;
    const gap: u16 = if (labels.len > 1 and inner.w >= labels.len * 28) 4 else 0;
    const total_gap: u16 = gap *| @as(u16, @intCast(labels.len - 1));
    const usable_w: u16 = inner.w -| total_gap;
    const base_w: u16 = usable_w / @as(u16, @intCast(labels.len));
    const rem: usize = usable_w % labels.len;

    var use_body = r.h >= 46;
    if (use_body) {
        for (labels) |lbl| {
            if (font.measureText(ctx.font(.body), lbl) +| 14 > base_w) {
                use_body = false;
                break;
            }
        }
    }
    const role: FontRole = if (use_body) .body else .caption;
    const seg_rad = @min(outer_rad -| 3, inner.h / 2);

    var cur_x: u16 = inner.x;
    for (labels, 0..) |lbl, i| {
        const seg_w: u16 = base_w +| (if (i < rem) @as(u16, 1) else 0);
        const seg_r = Rect.init(cur_x, inner.y, seg_w, inner.h);
        if (out_rects) |dst| {
            if (i < dst.len) dst[i] = seg_r;
        }
        const selected = i == selected_idx;
        if (selected) {
            prim.fillRoundedRect(ctx.surf, seg_r, seg_rad, th.accent);
        } else if (i > 0 and i - 1 != selected_idx and gap >= 2 and inner.h > 14) {
            const div_x = cur_x -| (gap / 2);
            ctx.surf.vline(div_x, inner.y +| 7, inner.h -| 14, th.border);
        }
        font.drawTextAligned(
            ctx.surf,
            ctx.font(role),
            seg_r.insetXY(4, 0),
            lbl,
            .center,
            if (selected) th.accent_fg else th.ink,
            if (selected) th.accent else th.surface,
        );
        cur_x = cur_x +| seg_w +| gap;
    }
}

/// Computes single-source minus/plus button rectangles for a stepper row at `rect`.
pub fn stepperRowRects(rect: Rect) StepperRects {
    if (rect.w < 140 or rect.h < 36) return .{};
    const pad_x: u16 = @min(14, rect.w / 16);
    const pad_y: u16 = @min(10, rect.h / 6);
    const btn_h: u16 = @min(rect.h -| (pad_y * 2), 54);
    const btn_w: u16 = @min(@max(btn_h, 48), @min(rect.w / 5, 64));
    const val_w: u16 = @min(@max(rect.w / 6, 84), 152);
    const gap: u16 = 8;

    const cluster_w = btn_w *| 2 +| val_w +| (gap * 2);
    if (cluster_w +| pad_x * 2 >= rect.w) {
        const tight_btn: u16 = @min(btn_h, rect.w / 5);
        const tight_val: u16 = @min(val_w, rect.w / 4);
        const by = rect.y +| (rect.h -| tight_btn) / 2;
        const px = rect.right() -| (pad_x +| tight_btn);
        const mx = px -| (tight_val +| gap * 2 +| tight_btn);
        return .{
            .minus = Rect.init(mx, by, tight_btn, tight_btn),
            .plus = Rect.init(px, by, tight_btn, tight_btn),
        };
    }

    const by: u16 = rect.y +| (rect.h -| btn_h) / 2;
    const plus_x: u16 = rect.right() -| (pad_x +| btn_w);
    const minus_x: u16 = plus_x -| (gap * 2 +| val_w +| btn_w);
    return .{
        .minus = Rect.init(minus_x, by, btn_w, btn_h),
        .plus = Rect.init(plus_x, by, btn_w, btn_h),
    };
}

fn drawStepperGlyph(ctx: RenderCtx, btn: Rect, is_plus: bool) void {
    const th = ctx.theme;
    const rad = @min(@as(u16, 10), btn.h / 2);
    prim.fillRoundedRect(ctx.surf, btn, rad, th.bg);
    prim.strokeRoundedRect(ctx.surf, btn, rad, 2, th.border_strong);

    const bar_len: u16 = @min(@max(btn.w / 3, 12), 20);
    const bar_t: u16 = 3;
    const cx: u16 = btn.x +| btn.w / 2;
    const cy: u16 = btn.y +| btn.h / 2;
    ctx.surf.fillRect(Rect.init(cx -| bar_len / 2, cy -| bar_t / 2, bar_len, bar_t), th.ink);
    if (is_plus) {
        ctx.surf.fillRect(Rect.init(cx -| bar_t / 2, cy -| bar_len / 2, bar_t, bar_len), th.ink);
    }
}

/// Draws a tactile E-Ink stepper row (`label`, `[-] value [+]`) and returns exact `StepperRects`
/// matching `stepperRowRects(rect)` for single-source render + touch hit-testing.
pub fn drawStepperRow(ctx: RenderCtx, rect: Rect, label: []const u8, value_text: []const u8) StepperRects {
    const r = rect.clamp(ctx.surf.width(), ctx.surf.height());
    const rects = stepperRowRects(r);
    if (r.w < 140 or r.h < 36) return rects;

    const th = ctx.theme;
    const rad = @min(th.radius_card, r.h / 3);
    prim.fillRoundedRect(ctx.surf, r, rad, th.surface);
    prim.strokeRoundedRect(ctx.surf, r, rad, 1, th.border);

    const lbl_pad: u16 = @min(18, r.w / 16);
    if (label.len > 0 and rects.minus.x > r.x +| lbl_pad +| 8) {
        const lbl_r = Rect.init(r.x +| lbl_pad, r.y +| 4, rects.minus.x -| (r.x +| lbl_pad +| 12), r.h -| 8);
        const role: FontRole = if (r.h >= 50) .body else .caption;
        font.drawTextAligned(ctx.surf, ctx.font(role), lbl_r, label, .left, th.ink, th.surface);
    }

    drawStepperGlyph(ctx, rects.minus, false);
    drawStepperGlyph(ctx, rects.plus, true);

    if (value_text.len > 0 and rects.plus.x > rects.minus.right() +| 4) {
        const val_r = Rect.init(rects.minus.right() +| 4, r.y +| 4, rects.plus.x -| (rects.minus.right() +| 8), r.h -| 8);
        const role: FontRole = if (r.h >= 48 and font.measureText(ctx.font(.body), value_text) <= val_r.w) .body else .caption;
        font.drawTextAligned(ctx.surf, ctx.font(role), val_r, value_text, .center, th.ink, th.surface);
    }
    return rects;
}

fn countDistinctGray4(surf: *const Surface, r: Rect) struct { has_dark: bool, has_light: bool } {
    var has_dark = false;
    var has_light = false;
    const cl = r.clamp(surf.width(), surf.height());
    var y: u16 = cl.y;
    while (y < cl.bottom()) : (y += 1) {
        var x: u16 = cl.x;
        while (x < cl.right()) : (x += 1) {
            const g4 = surf.getPixel(x, y).toGray4();
            if (g4 <= 3) has_dark = true;
            if (g4 >= 12) has_light = true;
        }
    }
    return .{ .has_dark = has_dark, .has_light = has_light };
}

test "chrome components render with 0 OOB and high contrast in epaper_light" {
    const w: u16 = 540;
    const h: u16 = 620;
    var fb: [(540 * 620) / 2]u8 = undefined;
    const themes = [_]Theme{Theme.epaper_light};
    const seg_labels = [_][]const u8{ "Name", "Size", "Type" };

    for (themes) |th| {
        var surf = Surface.init(w, h, &fb, .gray4);
        const ctx = RenderCtx{ .surf = &surf, .theme = &th };
        ctx.surf.clear(th.bg);

        // 1. Top bar
        const back_r = Rect.init(16, 12, 128, 44);
        const right_r = Rect.init(w - 116, 12, 100, 44);
        drawTopBar(ctx, "Files", back_r, "NEW", right_r);
        const top_c = countDistinctGray4(&surf, Rect.init(0, 0, w, 68));
        try std.testing.expect(top_c.has_dark and top_c.has_light);

        // 2. Segmented pills + single-source rects
        const seg_r = Rect.init(20, 84, w - 40, 52);
        var out_rects: [3]Rect = undefined;
        var ref_rects: [3]Rect = undefined;
        drawSegmentedPills(ctx, seg_r, &seg_labels, 1, &out_rects);
        try std.testing.expectEqual(@as(usize, 3), segmentedPillRects(seg_r, 3, &ref_rects));
        for (0..3) |i| {
            try std.testing.expectEqual(ref_rects[i], out_rects[i]);
            try std.testing.expect(!out_rects[i].isEmpty());
        }
        try std.testing.expect(out_rects[0].intersect(out_rects[1]).isEmpty());
        try std.testing.expect(out_rects[1].intersect(out_rects[2]).isEmpty());
        const seg_c = countDistinctGray4(&surf, seg_r);
        try std.testing.expect(seg_c.has_dark and seg_c.has_light);

        // 3. Stepper row + single-source StepperRects
        const step_r = Rect.init(20, 152, w - 40, 74);
        const drawn_s = drawStepperRow(ctx, step_r, "Line Spacing", "140%");
        const ref_s = stepperRowRects(step_r);
        try std.testing.expectEqual(ref_s, drawn_s);
        try std.testing.expect(!drawn_s.minus.isEmpty() and !drawn_s.plus.isEmpty());
        try std.testing.expect(drawn_s.minus.intersect(drawn_s.plus).isEmpty());
        try std.testing.expect(drawn_s.minus.right() < drawn_s.plus.x);
        const step_c = countDistinctGray4(&surf, step_r);
        try std.testing.expect(step_c.has_dark and step_c.has_light);

        // 4. Empty state with action button
        const empty_r = Rect.init(20, 240, w - 40, 290);
        const act_r = emptyStateActionRect(empty_r);
        drawEmptyState(ctx, empty_r, .storage, "Empty Folder", "Add files on your microSD card to browse them here.", "NEW FOLDER", act_r);
        const empty_c = countDistinctGray4(&surf, empty_r);
        try std.testing.expect(empty_c.has_dark and empty_c.has_light);

        // 5. Toast (both normal and inverted)
        const toast_r = Rect.init(60, 548, w - 120, 48);
        drawToast(ctx, toast_r, "SAVED", false);
        const toast_norm = countDistinctGray4(&surf, toast_r);
        try std.testing.expect(toast_norm.has_dark and toast_norm.has_light);
        drawToast(ctx, toast_r, "RENAMED", true);
        const toast_c = countDistinctGray4(&surf, toast_r);
        try std.testing.expect(toast_c.has_dark and toast_c.has_light);

        // 6. Modal frame with scrim, title, subtitle, and header rule
        const modal_r = Rect.init(48, 140, w - 96, 300);
        drawModalFrame(ctx, modal_r, "Delete File?", "This action cannot be undone.");
        const body_r = modalContentRect(modal_r, true);
        try std.testing.expect(!body_r.isEmpty());
        try std.testing.expect(body_r.y > modal_r.y + 80);
        try std.testing.expect(body_r.bottom() < modal_r.bottom());
        const modal_c = countDistinctGray4(&surf, modal_r);
        try std.testing.expect(modal_c.has_dark and modal_c.has_light);

        // 7. Narrow/optional variants (no subtitle, icon-only back, no action button)
        drawTopBar(ctx, "Home", Rect.init(12, 12, 44, 44), null, null);
        drawModalFrame(ctx, Rect.init(60, 160, 320, 180), "Confirm", null);
        drawEmptyState(ctx, Rect.init(20, 240, 240, 180), .book, "No Books", null, null, null);

        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}

test "RA8FW-2533 & RA8FW-2534: monochrome danger chrome and expandTouchHitbox >=44px" {
    const small = Rect.init(10, 10, 28, 28);
    const expanded = expandTouchHitbox(small, min_touch_compact_px, 400, 400);
    try std.testing.expect(expanded.w >= min_touch_compact_px and expanded.h >= min_touch_compact_px);
    try std.testing.expect(expanded.contains(15, 15));

    // Edge clamping stays inside bounds.
    const edge = expandTouchHitbox(Rect.init(390, 390, 10, 10), min_touch_standard_px, 400, 400);
    try std.testing.expectEqual(@as(u16, 400), edge.right());
    try std.testing.expectEqual(@as(u16, 400), edge.bottom());
    try std.testing.expectEqual(@as(u16, min_touch_standard_px), edge.w);

    var fb: [(320 * 240) / 2]u8 = undefined;
    var surf = Surface.init(320, 240, &fb, .gray4);
    for ([_]Theme{ Theme.epaper_light, Theme.epaper_dark, Theme.high_contrast_light, Theme.high_contrast_dark }) |th| {
        const ctx = RenderCtx{ .surf = &surf, .theme = &th };
        surf.clear(th.bg);
        drawDangerBadge(ctx, Rect.init(16, 12, 160, 36), "FACTORY RESET");
        drawDangerBanner(ctx, Rect.init(16, 56, 288, 72), "Destructive Action", "Erases settings and media.");
        drawDangerModalFrame(ctx, Rect.init(24, 24, 272, 192), "Confirm Reset", "Cannot be undone");
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}
