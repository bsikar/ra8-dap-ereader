//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth layout geometry for all E-Reader screens (`layout.zig`).
//! Both `render.zig` / `render_sheets.zig` and `controller.zig` compute widget
//! rectangles from this module so rendering and touch hit-testing can never drift.
//! Scales cleanly from 1072x1448 E-Paper to compact 480x800 OLED viewports.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const library_mod = @import("library.zig");
const settings_mod = @import("settings.zig");

pub const Rect = ui_gfx.Rect;

pub const LibraryLayout = struct {
    viewport: Rect,
    header: Rect,
    search_box: Rect,
    view_pill: Rect,
    sort_pill: Rect,
    tabs_bar: Rect,
    all_tab: Rect,
    content: Rect,
    footer: Rect,
    footer_left: Rect,
    footer_right: Rect,

    pub fn compute(w: u16, h: u16) LibraryLayout {
        const vp = Rect.init(0, 0, w, h);
        const top_s = vp.splitTop(64);
        const tabs_s = top_s.rest.splitTop(46);
        const bot_s = tabs_s.rest.splitBottom(40);

        const content = if (bot_s.rest.h > 8)
            Rect.init(bot_s.rest.x, bot_s.rest.y + 8, bot_s.rest.w, bot_s.rest.h - 8)
        else
            bot_s.rest;

        const hdr_in = top_s.top.insetXY(16, 11);
        const sort_w: u16 = @min(116, hdr_in.w / 3);
        const view_w: u16 = @min(108, hdr_in.w / 3);
        const r1 = hdr_in.splitRight(sort_w);
        const r2 = r1.rest.splitRight(@min(12, r1.rest.w));
        const r3 = r2.rest.splitRight(view_w);
        const r4 = r3.rest.splitRight(@min(12, r3.rest.w));

        const search_box = if (r4.rest.w >= 48) r4.rest else Rect{};
        const view_pill = Rect.init(r3.right.x, 12, r3.right.w, @min(40, top_s.top.h -| 12));
        const sort_pill = Rect.init(r1.right.x, 12, r1.right.w, @min(40, top_s.top.h -| 12));
        const all_tab = Rect.init(16, tabs_s.top.y + 7, @min(72, w -| 32), @min(32, tabs_s.top.h -| 14));

        const foot_in = bot_s.bottom.insetXY(24, 8);
        const foot_split = foot_in.splitLeft(foot_in.w / 2);

        return .{
            .viewport = vp,
            .header = top_s.top,
            .search_box = search_box,
            .view_pill = view_pill,
            .sort_pill = sort_pill,
            .tabs_bar = tabs_s.top,
            .all_tab = all_tab,
            .content = content,
            .footer = bot_s.bottom,
            .footer_left = foot_split.left,
            .footer_right = foot_split.rest,
        };
    }

    pub fn shelfMetrics(self: LibraryLayout, shelf: *const library_mod.LibraryShelf) library_mod.LayoutMetrics {
        return shelf.layoutMetrics(self.viewport.w -| 24, self.content.h);
    }

    pub fn collectionTabRect(self: LibraryLayout, tab_x: u16, name_len: usize) ?Rect {
        const tab_w: u16 = @min(@as(u16, @intCast(name_len)) *| 12 +| 24, 180);
        if (@as(u32, tab_x) + @as(u32, tab_w) + 16 > self.viewport.w) return null;
        return Rect.init(tab_x, self.tabs_bar.y + 7, tab_w, @min(32, self.tabs_bar.h -| 14));
    }

    pub fn gridCardRect(self: LibraryLayout, col: usize, row: usize, metrics: library_mod.LayoutMetrics) Rect {
        const cx_u32: u32 = 12 + @as(u32, @intCast(col)) * @as(u32, metrics.cell_width_px) + 10;
        const cy_u32: u32 = @as(u32, self.content.y) + @as(u32, @intCast(row)) * @as(u32, metrics.cell_height_px) + 8;
        const max_y = self.footer.y -| 2;
        if (cx_u32 >= self.viewport.w or cy_u32 >= max_y) return .{};
        return Rect.init(
            @intCast(cx_u32),
            @intCast(cy_u32),
            metrics.cell_width_px -| 20,
            metrics.cell_height_px -| 16,
        ).clamp(self.viewport.w, max_y);
    }

    pub fn listRowRect(self: LibraryLayout, slot: usize, metrics: library_mod.LayoutMetrics) Rect {
        const ry_u32: u32 = @as(u32, self.content.y) + @as(u32, @intCast(slot)) * @as(u32, metrics.cell_height_px) + 6;
        const max_y = self.footer.y -| 2;
        if (ry_u32 >= max_y) return .{};
        return Rect.init(
            18,
            @intCast(ry_u32),
            self.viewport.w -| 36,
            metrics.cell_height_px -| 12,
        ).clamp(self.viewport.w, max_y);
    }
};

pub const ReadingLayout = struct {
    viewport: Rect,
    header_dir_pill: Rect,
    header_title: Rect,
    bookmark_icon: Rect,
    page_rect: Rect,
    footer_bar: Rect,
    footer_left: Rect,
    footer_center: Rect,
    footer_right: Rect,
    hud_bar: Rect,
    hud_shadow: Rect,
    hud_slots: [6]Rect,

    pub fn compute(w: u16, h: u16, margins: settings_mod.Margins, rtl: bool) ReadingLayout {
        const vp = Rect.init(0, 0, w, h);
        const m = margins.clamped();
        const cw = m.contentWidth(w);
        const ch = m.contentHeight(h);
        const page_rect = Rect.init(m.left, m.top, cw, ch).clamp(w, h);

        const header_y: u16 = @min(m.top / 3, 18);
        const badge_w: u16 = @min(60, cw / 3);
        const badge_x: u16 = if (rtl) m.left else (m.left +| cw -| badge_w);
        const header_dir_pill = Rect.init(badge_x, header_y, badge_w, 24).clamp(w, h);

        const title_x: u16 = if (rtl) m.left +| badge_w +| 14 else m.left;
        const title_w: u16 = cw -| (badge_w +| 20);
        const header_title = Rect.init(title_x, header_y, title_w, 24).clamp(w, h);

        const bm_x: u16 = if (rtl) m.left +| 2 else (m.left +| cw -| 28);
        const bookmark_icon = Rect.init(bm_x, m.top, 28, 28).clamp(w, h);

        // Footer progress bar at exact y = h - 42, h = 8 (preserves RTL/LTR test at y = 1410).
        const fy: u16 = h -| 42;
        const footer_bar = if (h > 48) Rect.init(m.left, fy, cw, 8).clamp(w, h) else Rect{};
        const label_y: u16 = fy +| 12;
        const label_h: u16 = @min(24, h -| label_y);
        const pct_w: u16 = @min(84, cw / 3);
        const pg_w: u16 = @min(180, cw / 2);

        const footer_left = if (h > 48)
            Rect.init(m.left, label_y, if (rtl) pct_w else pg_w, label_h).clamp(w, h)
        else
            Rect{};
        const footer_right = if (h > 48)
            Rect.init(m.left +| cw -| (if (rtl) pg_w else pct_w), label_y, if (rtl) pg_w else pct_w, label_h).clamp(w, h)
        else
            Rect{};
        const center_x = m.left +| pg_w +| 10;
        const center_w = cw -| (pg_w *| 2 +| 20);
        const footer_center = if (h > 48 and cw >= 460 and center_w >= 80)
            Rect.init(center_x, label_y, center_w, label_h).clamp(w, h)
        else
            Rect{};

        const hud_bar = vp.splitTop(60).top;
        const hud_shadow = if (h > 66) Rect.init(0, 60, w, 6) else Rect{};
        var hud_slots: [6]Rect = @splat(.{});
        const zone_w: u16 = w / 6;
        for (0..6) |zi| {
            const zx: u16 = @intCast(zi * @as(usize, zone_w));
            const zw: u16 = if (zi == 5) (w -| zx) else zone_w;
            hud_slots[zi] = Rect.init(zx, 0, zw, hud_bar.h);
        }

        return .{
            .viewport = vp,
            .header_dir_pill = header_dir_pill,
            .header_title = header_title,
            .bookmark_icon = bookmark_icon,
            .page_rect = page_rect,
            .footer_bar = footer_bar,
            .footer_left = footer_left,
            .footer_center = footer_center,
            .footer_right = footer_right,
            .hud_bar = hud_bar,
            .hud_shadow = hud_shadow,
            .hud_slots = hud_slots,
        };
    }

    pub fn hudPillRect(self: ReadingLayout, idx: usize) Rect {
        return self.hud_slots[idx].insetXY(8, 10);
    }
};

pub const TocLayout = struct {
    viewport: Rect,
    drawer: Rect,
    shadow: Rect,
    header: Rect,
    header_title: Rect,
    header_count: Rect,
    rows_area: Rect,

    pub const ROW_TOP: u16 = 72;
    pub const ROW_PITCH: u16 = 54;
    pub const ROW_HEIGHT: u16 = 48;

    pub fn compute(w: u16, h: u16, rtl: bool) TocLayout {
        const vp = Rect.init(0, 0, w, h);
        const drawer_w: u16 = @intCast(@min(@max((@as(u32, w) * 3) / 5, 280), @as(u32, w)));
        const drawer_x: u16 = if (rtl) (w - drawer_w) else 0;
        const drawer = Rect.init(drawer_x, 0, drawer_w, h);

        const sh_w: u16 = 14;
        const shadow = if (!rtl and @as(u32, drawer_x) + @as(u32, drawer_w) + sh_w <= w)
            Rect.init(drawer_x + drawer_w, 0, sh_w, h)
        else if (rtl and drawer_x >= sh_w)
            Rect.init(drawer_x - sh_w, 0, sh_w, h)
        else
            Rect{};

        const hdr = Rect.init(drawer.x +| 2, 2, drawer.w -| 4, @min(57, h -| 2));
        const has_count = drawer.w >= 240;
        const count_w: u16 = if (has_count) 86 else 0;
        const header_count = if (has_count)
            Rect.init(drawer.x +| drawer.w -| 104, 15, count_w, 30)
        else
            Rect{};
        const header_title = Rect.init(
            drawer.x +| 54,
            12,
            drawer.w -| (if (has_count) @as(u16, 168) else @as(u16, 72)),
            36,
        );
        const rows_area = Rect.init(drawer.x +| 14, ROW_TOP, drawer.w -| 28, h -| (ROW_TOP +| 12));

        return .{
            .viewport = vp,
            .drawer = drawer,
            .shadow = shadow,
            .header = hdr,
            .header_title = header_title,
            .header_count = header_count,
            .rows_area = rows_area,
        };
    }

    pub fn rowRect(self: TocLayout, index: usize) ?Rect {
        const y_u32: u32 = @as(u32, ROW_TOP) + @as(u32, @intCast(index)) * ROW_PITCH;
        if (y_u32 + ROW_PITCH > self.viewport.h -| 12) return null;
        return Rect.init(self.rows_area.x, @intCast(y_u32), self.rows_area.w, ROW_HEIGHT);
    }
};

pub const DrawerHeaderLayout = struct {
    viewport: Rect,
    header: Rect,
    back_pill: Rect,
    title: Rect,
    badge_pill: Rect,
    body: Rect,

    pub fn compute(w: u16, h: u16) DrawerHeaderLayout {
        const vp = Rect.init(0, 0, w, h);
        const top_s = vp.splitTop(64);
        const back_w: u16 = @min(128, w / 3);
        const back_pill = Rect.init(16, 12, back_w, @min(40, top_s.top.h -| 12));
        const has_badge = w >= 380;
        const badge_w: u16 = if (has_badge) @min(196, w / 3) else 0;
        const badge_pill = if (has_badge)
            Rect.init(w -| (badge_w +| 16), 14, badge_w, 36)
        else
            Rect{};
        const title_x = back_pill.right() +| 16;
        const title_right = if (has_badge) badge_pill.x -| 12 else w -| 16;
        const title = Rect.init(title_x, 14, title_right -| title_x, 36);
        const body = top_s.rest.insetXY(@min(24, w / 16), 16);

        return .{
            .viewport = vp,
            .header = top_s.top,
            .back_pill = back_pill,
            .title = title,
            .badge_pill = badge_pill,
            .body = body,
        };
    }
};

pub const SettingsLayout = struct {
    viewport: Rect,
    header: Rect,
    back_pill: Rect,
    header_title: Rect,
    theme_pill: Rect,
    typo_label: Rect,
    font_pills: [5]Rect,
    typo_summary: Rect,
    font_dec_pill: Rect,
    font_inc_pill: Rect,
    fl_label: Rect,
    fl_summary: Rect,
    bright_label: Rect,
    bright_slider: Rect,
    bright_hit: Rect,
    bright_val: Rect,
    warm_label: Rect,
    warm_slider: Rect,
    warm_hit: Rect,
    warm_val: Rect,
    dir_label: Rect,
    dir_row: Rect,
    dir_cadence_hit: Rect,
    dir_rtl_hit: Rect,
    dir_toggle: Rect,
    layout_card: Rect,
    margin_label: Rect,
    margin_pills: [3]Rect,
    spacing_label: Rect,
    spacing_pills: [3]Rect,
    refresh_card: Rect,
    refresh_cards: [3]Rect,
    preview_card: Rect,
    preview_body: Rect,

    pub fn compute(w: u16, h: u16) SettingsLayout {
        const vp = Rect.init(0, 0, w, h);
        const top_s = vp.splitTop(64);
        const pad_x: u16 = if (w >= 420) 24 else 12;
        const row_w: u16 = w -| (pad_x * 2);

        const back_w: u16 = @min(128, w / 3);
        const theme_w: u16 = @min(136, w / 3);
        const back_pill = Rect.init(16, 12, back_w, @min(40, top_s.top.h -| 12));
        const theme_pill = Rect.init(w -| (theme_w +| 16), 12, theme_w, @min(40, top_s.top.h -| 12));
        const hdr_tx = back_pill.right() +| 16;
        const header_title = Rect.init(hdr_tx, 14, (theme_pill.x -| 12) -| hdr_tx, 36);

        // Section 1: Typography (y = 84..218).
        const typo_label = Rect.init(pad_x, 84, row_w, 22).clamp(w, h);
        var font_pills: [5]Rect = @splat(.{});
        if (w >= 980) {
            // Exact 1072px geometry preserved 1:1 (x = 24 + i*188, w = 176).
            for (0..5) |i| {
                font_pills[i] = Rect.init(24 + @as(u16, @intCast(i)) * 188, 114, 176, 40).clamp(w, h);
            }
        } else {
            const band = Rect.init(pad_x, 114, row_w, 40).clamp(w, h);
            for (0..5) |i| {
                font_pills[i] = band.gridCell(5, 1, @intCast(i), 0, 6, 0);
            }
        }

        const has_size_btns = w > 220;
        const dec_w: u16 = if (w >= 640) 80 else 64;
        const inc_w: u16 = if (w >= 640) 84 else 64;
        const font_inc_pill = if (has_size_btns)
            Rect.init(w -| (inc_w +| pad_x), 176, inc_w, 38).clamp(w, h)
        else
            Rect{};
        const font_dec_pill = if (has_size_btns)
            Rect.init(font_inc_pill.x -| (dec_w +| 8), 176, dec_w, 38).clamp(w, h)
        else
            Rect{};
        const sum_w = if (has_size_btns) (font_dec_pill.x -| 12) -| pad_x else row_w;
        const typo_summary = Rect.init(pad_x, 172, sum_w, 46).clamp(w, h);

        // Section 2: Frontlight (y = 238..392).
        const fl_label = Rect.init(pad_x, 238, row_w, 22).clamp(w, h);
        const fl_summary = Rect.init(pad_x, 264, row_w, 46).clamp(w, h);
        const slider_x: u16 = if (w >= 640) 200 else @min(156, w / 3);
        const val_w: u16 = 68;
        const bar_w: u16 = (w -| pad_x -| val_w -| 14) -| slider_x;
        const lbl_w: u16 = (slider_x -| 8) -| (pad_x +| 28);

        const bright_label = Rect.init(pad_x +| 28, 320, lbl_w, 28).clamp(w, h);
        const bright_slider = if (bar_w >= 40) Rect.init(slider_x, 320, bar_w, 28).clamp(w, h) else Rect{};
        const bright_hit = if (bar_w >= 40) Rect.init(slider_x, 316, bar_w, 36).clamp(w, h) else Rect{};
        const bright_val = if (bar_w >= 40) Rect.init(slider_x +| bar_w +| 14, 320, val_w, 28).clamp(w, h) else Rect{};

        const warm_label = Rect.init(pad_x +| 28, 356, lbl_w, 28).clamp(w, h);
        const warm_slider = if (bar_w >= 40) Rect.init(slider_x, 356, bar_w, 28).clamp(w, h) else Rect{};
        const warm_hit = if (bar_w >= 40) Rect.init(slider_x, 352, bar_w, 36).clamp(w, h) else Rect{};
        const warm_val = if (bar_w >= 40) Rect.init(slider_x +| bar_w +| 14, 356, val_w, 28).clamp(w, h) else Rect{};

        // Section 3: Display & Reading Direction (y = 410..486).
        const has_dir = h >= 486;
        const dir_label = if (has_dir) Rect.init(pad_x, 410, row_w, 22) else Rect{};
        const dir_row = if (has_dir) Rect.init(pad_x, 440, row_w, 46) else Rect{};
        const dir_split = dir_row.splitLeft(dir_row.w / 2);
        const dir_toggle = if (has_dir and dir_row.w >= 340)
            Rect.init(dir_row.right() -| 106, dir_row.y + 1, 96, 44)
        else
            Rect{};

        // Section 4: Page Layout (Margins & Line Space, y = 510..672).
        const has_layout = h >= 676 and w >= 420;
        const layout_card = if (has_layout) Rect.init(pad_x, 510, row_w, 162) else Rect{};
        const ctrl_x: u16 = if (w >= 640) 240 else pad_x +| 136;
        const ctrl_w: u16 = (w -| 40) -| ctrl_x;
        const margin_label = if (has_layout) Rect.init(pad_x +| 16, 560, (ctrl_x -| 12) -| (pad_x +| 16), 30) else Rect{};
        const spacing_label = if (has_layout) Rect.init(pad_x +| 16, 618, (ctrl_x -| 12) -| (pad_x +| 16), 30) else Rect{};
        var margin_pills: [3]Rect = @splat(.{});
        var spacing_pills: [3]Rect = @splat(.{});
        if (has_layout and ctrl_w >= 96) {
            const m_band = Rect.init(ctrl_x, 554, ctrl_w, 42);
            const s_band = Rect.init(ctrl_x, 612, ctrl_w, 42);
            const gap: u16 = if (w >= 640) 12 else 6;
            for (0..3) |i| {
                margin_pills[i] = m_band.gridCell(3, 1, @intCast(i), 0, gap, 0);
                spacing_pills[i] = s_band.gridCell(3, 1, @intCast(i), 0, gap, 0);
            }
        }

        // Section 5: E-Ink Refresh Mode (y = 696..840 on tall viewports; compact y = 688..792 on 480x800).
        const has_refresh = h >= 796 and w >= 420;
        const rf_y: u16 = if (h >= 844) 696 else 684;
        const rf_h: u16 = if (h >= 844) 144 else (h -| rf_y -| 8);
        const refresh_card = if (has_refresh) Rect.init(pad_x, rf_y, row_w, rf_h) else Rect{};
        var refresh_cards: [3]Rect = @splat(.{});
        if (has_refresh and rf_h >= 80) {
            const card_y = rf_y + (if (h >= 844) @as(u16, 44) else @as(u16, 30));
            const card_h = @min(82, (rf_y +| rf_h) -| card_y -| 8);
            const band = Rect.init(pad_x +| 16, card_y, row_w -| 32, card_h);
            const gap: u16 = if (w >= 640) 14 else 8;
            for (0..3) |i| {
                refresh_cards[i] = band.gridCell(3, 1, @intCast(i), 0, gap, 0);
            }
        }

        // Section 6: Live Editorial Typography Preview (y = 864..1080 on tall viewports).
        const has_preview = h >= 1090 and w >= 420;
        const preview_card = if (has_preview) Rect.init(pad_x, 864, row_w, 216) else Rect{};
        const preview_body = if (has_preview) Rect.init(pad_x +| 20, 920, row_w -| 40, 144) else Rect{};

        return .{
            .viewport = vp,
            .header = top_s.top,
            .back_pill = back_pill,
            .header_title = header_title,
            .theme_pill = theme_pill,
            .typo_label = typo_label,
            .font_pills = font_pills,
            .typo_summary = typo_summary,
            .font_dec_pill = font_dec_pill,
            .font_inc_pill = font_inc_pill,
            .fl_label = fl_label,
            .fl_summary = fl_summary,
            .bright_label = bright_label,
            .bright_slider = bright_slider,
            .bright_hit = bright_hit,
            .bright_val = bright_val,
            .warm_label = warm_label,
            .warm_slider = warm_slider,
            .warm_hit = warm_hit,
            .warm_val = warm_val,
            .dir_label = dir_label,
            .dir_row = dir_row,
            .dir_cadence_hit = dir_split.left,
            .dir_rtl_hit = dir_split.rest,
            .dir_toggle = dir_toggle,
            .layout_card = layout_card,
            .margin_label = margin_label,
            .margin_pills = margin_pills,
            .spacing_label = spacing_label,
            .spacing_pills = spacing_pills,
            .refresh_card = refresh_card,
            .refresh_cards = refresh_cards,
            .preview_card = preview_card,
            .preview_body = preview_body,
        };
    }
};

pub const ConflictLayout = struct {
    viewport: Rect,
    modal: Rect,
    header: Rect,
    local_card: Rect,
    remote_card: Rect,
    keep_local_pill: Rect,
    use_remote_pill: Rect,
    left_half: Rect,
    right_half: Rect,

    pub fn compute(w: u16, h: u16) ConflictLayout {
        const vp = Rect.init(0, 0, w, h);
        const halves = vp.splitLeft(w / 2);
        if (w < 96 or h < 180) {
            return .{
                .viewport = vp,
                .modal = .{},
                .header = .{},
                .local_card = .{},
                .remote_card = .{},
                .keep_local_pill = .{},
                .use_remote_pill = .{},
                .left_half = halves.left,
                .right_half = halves.rest,
            };
        }

        const mw: u16 = @min(w -| 64, 860);
        const mh: u16 = @min(h -| 140, 420);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const modal = Rect.init(mx, my, mw, mh);
        const hdr = Rect.init(modal.x + 2, modal.y + 2, modal.w -| 4, 56);
        const row_w = modal.w -| 48;
        const local_card = if (modal.h >= 240) Rect.init(modal.x + 24, modal.y + 80, row_w, 58) else Rect{};
        const remote_card = if (modal.h >= 240) Rect.init(modal.x + 24, modal.y + 154, row_w, 58) else Rect{};

        const btn_band = Rect.init(modal.x + 24, modal.y + modal.h -| 76, modal.w -| 48, 52);
        const keep_local_pill = btn_band.gridCell(2, 1, 0, 0, 24, 0);
        const use_remote_pill = btn_band.gridCell(2, 1, 1, 0, 24, 0);

        return .{
            .viewport = vp,
            .modal = modal,
            .header = hdr,
            .local_card = local_card,
            .remote_card = remote_card,
            .keep_local_pill = keep_local_pill,
            .use_remote_pill = use_remote_pill,
            .left_half = halves.left,
            .right_half = halves.rest,
        };
    }
};

fn expectInside(vp: Rect, r: Rect) !void {
    if (r.isEmpty()) return;
    try std.testing.expect(r.x >= vp.x and r.y >= vp.y);
    try std.testing.expect(@as(u32, r.x) + r.w <= @as(u32, vp.x) + vp.w);
    try std.testing.expect(@as(u32, r.y) + r.h <= @as(u32, vp.y) + vp.h);
}

fn expectDisjointSlice(rects: []const Rect) !void {
    for (rects, 0..) |a, i| {
        if (a.isEmpty()) continue;
        for (rects[i + 1 ..]) |b| {
            if (b.isEmpty()) continue;
            try std.testing.expect(a.intersect(b).isEmpty());
        }
    }
}

test "layout.zig computes non-overlapping in-bounds rects at 1072x1408 and 480x800" {
    const viewports = [_][2]u16{ .{ 1072, 1408 }, .{ 1072, 1448 }, .{ 480, 800 } };
    const margins = settings_mod.Margins{};

    for (viewports) |dim| {
        const w = dim[0];
        const h = dim[1];
        const vp = Rect.init(0, 0, w, h);

        // 1. Library layout.
        const lib = LibraryLayout.compute(w, h);
        try expectInside(vp, lib.header);
        try expectInside(vp, lib.tabs_bar);
        try expectInside(vp, lib.content);
        try expectInside(vp, lib.footer);
        try expectDisjointSlice(&.{ lib.header, lib.tabs_bar, lib.content, lib.footer });
        try expectDisjointSlice(&.{ lib.search_box, lib.view_pill, lib.sort_pill });
        try expectDisjointSlice(&.{ lib.footer_left, lib.footer_right });

        // 2. Reading layout (LTR + RTL).
        for ([_]bool{ false, true }) |rtl| {
            const rd = ReadingLayout.compute(w, h, margins, rtl);
            try expectInside(vp, rd.page_rect);
            try expectInside(vp, rd.footer_bar);
            try expectDisjointSlice(&.{ rd.header_dir_pill, rd.header_title });
            try expectDisjointSlice(&.{ rd.footer_left, rd.footer_center, rd.footer_right });
            try expectDisjointSlice(&rd.hud_slots);
        }

        // 3. TOC drawer layout.
        const toc = TocLayout.compute(w, h, false);
        try expectInside(vp, toc.drawer);
        try expectInside(vp, toc.shadow);
        try expectDisjointSlice(&.{ toc.drawer, toc.shadow });
        if (toc.rowRect(0)) |r0| {
            if (toc.rowRect(1)) |r1| {
                try expectDisjointSlice(&.{ r0, r1 });
            }
        }

        // 4. Settings sheet layout.
        const st = SettingsLayout.compute(w, h);
        try expectDisjointSlice(&.{ st.back_pill, st.header_title, st.theme_pill });
        try expectDisjointSlice(&st.font_pills);
        try expectDisjointSlice(&.{ st.typo_summary, st.font_dec_pill, st.font_inc_pill });
        try expectDisjointSlice(&.{ st.bright_label, st.bright_hit, st.bright_val });
        try expectDisjointSlice(&.{ st.warm_label, st.warm_hit, st.warm_val });
        try expectDisjointSlice(&.{ st.bright_hit, st.warm_hit });
        try expectDisjointSlice(&.{ st.dir_cadence_hit, st.dir_rtl_hit });
        try expectDisjointSlice(&st.margin_pills);
        try expectDisjointSlice(&st.spacing_pills);
        try expectDisjointSlice(&st.refresh_cards);
        try expectDisjointSlice(&.{ st.header, st.dir_row, st.layout_card, st.refresh_card, st.preview_card });
        for (st.font_pills) |r| try expectInside(vp, r);
        for (st.margin_pills) |r| try expectInside(vp, r);
        for (st.spacing_pills) |r| try expectInside(vp, r);
        for (st.refresh_cards) |r| try expectInside(vp, r);

        // 5. DrawerHeader + Conflict modal.
        const dh = DrawerHeaderLayout.compute(w, h);
        try expectDisjointSlice(&.{ dh.back_pill, dh.title, dh.badge_pill });
        try expectDisjointSlice(&.{ dh.header, dh.body });

        const cf = ConflictLayout.compute(w, h);
        try expectInside(vp, cf.modal);
        try expectDisjointSlice(&.{ cf.header, cf.local_card, cf.remote_card, cf.keep_local_pill });
        try expectDisjointSlice(&.{ cf.keep_local_pill, cf.use_remote_pill });
    }
}
