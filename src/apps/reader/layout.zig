//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth layout geometry for all E-Reader screens (`layout.zig`).
//! Both `render.zig` / `render_sheets.zig` and `controller.zig` compute widget
//! rectangles from this module so rendering and touch hit-testing can never drift.
//! Scales cleanly from 1072x1448 E-Paper to compact 480x800 viewports.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const library_mod = @import("library.zig");
const settings_mod = @import("settings.zig");

pub const Rect = ui_gfx.Rect;

pub const LibraryLayout = struct {
    viewport: Rect,
    header: Rect,
    home_pill: Rect,
    search_box: Rect,
    view_pill: Rect,
    sort_pill: Rect,
    tabs_bar: Rect,
    all_tab: Rect,
    epub_tab: Rect,
    cbz_tab: Rect,
    content: Rect,
    footer: Rect,
    footer_left: Rect,
    footer_right: Rect,

    pub fn compute(w: u16, h: u16) LibraryLayout {
        return computeForShelf(w, h, true);
    }

    pub fn computeForShelf(w: u16, h: u16, show_tabs: bool) LibraryLayout {
        const vp = Rect.init(0, 0, w, h);
        const top_s = vp.splitTop(64);
        const tabs_bar = if (show_tabs) top_s.rest.splitTop(46).top else Rect{};
        const after_tabs = if (show_tabs) top_s.rest.splitTop(46).rest else top_s.rest;
        const bot_s = after_tabs.splitBottom(40);

        const content = if (bot_s.rest.h > 8)
            Rect.init(bot_s.rest.x, bot_s.rest.y + 8, bot_s.rest.w, bot_s.rest.h - 8)
        else
            bot_s.rest;

        const hdr_in = top_s.top.insetXY(16, 11);
        const home_w: u16 = @min(108, hdr_in.w / 3);
        const l1 = hdr_in.splitLeft(home_w);
        const l2 = l1.rest.splitLeft(@min(12, l1.rest.w));
        const sort_w: u16 = @min(160, l2.rest.w / 2);
        const view_w: u16 = @min(48, l2.rest.w / 3);
        const r1 = l2.rest.splitRight(sort_w);
        const r2 = r1.rest.splitRight(@min(12, r1.rest.w));
        const r3 = r2.rest.splitRight(view_w);
        const r4 = r3.rest.splitRight(@min(12, r3.rest.w));

        const home_pill = Rect.init(16, 12, home_w, @min(40, top_s.top.h -| 12));
        const search_box = if (r4.rest.w >= 48) r4.rest else Rect{};
        const view_pill = Rect.init(r3.right.x, 12, r3.right.w, @min(40, top_s.top.h -| 12));
        const sort_pill = Rect.init(r1.right.x, 12, r1.right.w, @min(40, top_s.top.h -| 12));

        const tab_h: u16 = if (show_tabs) @min(32, tabs_bar.h -| 14) else 0;
        const tab_y: u16 = if (show_tabs) tabs_bar.y +| 7 else 0;
        const all_tab = if (show_tabs) Rect.init(16, tab_y, @min(72, w -| 32), tab_h) else Rect{};
        const epub_x: u16 = all_tab.right() +| 10;
        const epub_tab = if (show_tabs and epub_x + 84 + 16 <= w) Rect.init(epub_x, tab_y, 84, tab_h) else Rect{};
        const cbz_x: u16 = epub_tab.right() +| 10;
        const cbz_tab = if (show_tabs and !epub_tab.isEmpty() and cbz_x + 76 + 16 <= w) Rect.init(cbz_x, tab_y, 76, tab_h) else Rect{};

        const foot_in = bot_s.bottom.insetXY(24, 8);
        const foot_split = foot_in.splitLeft(foot_in.w / 2);

        return .{
            .viewport = vp,
            .header = top_s.top,
            .home_pill = home_pill,
            .search_box = search_box,
            .view_pill = view_pill,
            .sort_pill = sort_pill,
            .tabs_bar = tabs_bar,
            .all_tab = all_tab,
            .epub_tab = epub_tab,
            .cbz_tab = cbz_tab,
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
    dogear_zone: Rect,
    page_rect: Rect,
    empty_back_pill: Rect,
    empty_open_lib_pill: Rect,
    footer_bar: Rect,
    footer_hit: Rect,
    footer_left: Rect,
    footer_center: Rect,
    footer_right: Rect,
    hud_bar: Rect,
    hud_shadow: Rect,
    hud_slots: [6]Rect,

    pub fn compute(w: u16, h: u16, margins: settings_mod.Margins, rtl: bool) ReadingLayout {
        return computeWithChrome(w, h, margins, rtl, true, .full);
    }

    pub fn computeForSettings(w: u16, h: u16, s: settings_mod.ReaderSettings, rtl: bool) ReadingLayout {
        return computeWithChrome(w, h, s.margins, rtl, s.show_status_bar, s.effectiveFooterStyle());
    }

    pub fn computeWithChrome(
        w: u16,
        h: u16,
        margins: settings_mod.Margins,
        rtl: bool,
        show_status_bar: bool,
        footer_style: settings_mod.FooterStyle,
    ) ReadingLayout {
        const vp = Rect.init(0, 0, w, h);
        const m = margins.clamped();
        const cw = m.contentWidth(w);
        const eff_top: u16 = if (show_status_bar) m.top else @min(m.top, @max(m.top -| 24, 12));
        const eff_bot: u16 = switch (footer_style) {
            .full => m.bottom,
            .compact => @min(m.bottom, @max(m.bottom -| 18, 28)),
            .hidden => @min(m.bottom, @max(m.bottom -| 36, 12)),
        };
        const used_v: u32 = @as(u32, eff_top) + @as(u32, eff_bot);
        const ch: u16 = if (used_v >= h) 1 else @intCast(@as(u32, h) - used_v);
        const page_rect = Rect.init(m.left, eff_top, cw, ch).clamp(w, h);
        const pad_x: u16 = if (cw >= 640) 32 else @min(20, cw / 10);
        const text_x: u16 = m.left +| pad_x;
        const text_w: u16 = @max(cw -| (pad_x * 2), 16);

        const header_y: u16 = @min(m.top / 3, 18);
        const badge_w: u16 = if (rtl) @min(60, text_w / 3) else 0;
        const header_dir_pill = if (show_status_bar and rtl) Rect.init(text_x, header_y, badge_w, 24).clamp(w, h) else Rect{};

        const title_x: u16 = if (rtl) text_x +| badge_w +| 14 else text_x;
        const title_w: u16 = if (rtl) text_w -| (badge_w +| 20) else text_w;
        const header_title = if (show_status_bar) Rect.init(title_x, header_y, title_w, 24).clamp(w, h) else Rect{};

        const bm_x: u16 = if (rtl) text_x +| 2 else (text_x +| text_w -| 28);
        const bookmark_icon = Rect.init(bm_x, eff_top, 28, 28).clamp(w, h);
        const de_sz: u16 = @min(96, @min(w / 6, h / 8));
        const dogear_zone = if (de_sz >= 32) Rect.init(w -| de_sz, 0, de_sz, de_sz).clamp(w, h) else Rect{};

        const empty_back_pill = Rect.init(16, 12, @min(144, w / 2), @min(40, h -| 12)).clamp(w, h);
        const empty_open_lib_pill = ui_gfx.chrome.emptyStateActionRect(page_rect).clamp(w, h);

        // Refined 4px hairline progress bar aligned cleanly to the prose column.
        const fy: u16 = h -| 46;
        const footer_bar = if (footer_style == .full and h > 52) Rect.init(text_x, fy, text_w, 4).clamp(w, h) else Rect{};
        const fhit_y: u16 = if (footer_style == .full) (h -| 50) else (h -| 36);
        const footer_hit = if (footer_style != .hidden and h > 52) Rect.init(text_x, fhit_y, text_w, h -| fhit_y).clamp(w, h) else Rect{};
        const label_y: u16 = switch (footer_style) {
            .full => fy +| 10,
            .compact => h -| 26,
            .hidden => h,
        };
        const label_h: u16 = if (footer_style == .hidden) 0 else @min(24, h -| label_y);
        const pct_w: u16 = @min(84, text_w / 3);
        const pg_w: u16 = @min(260, text_w / 2);

        const footer_left = if (footer_style != .hidden and h > 52)
            Rect.init(text_x, label_y, if (rtl) pct_w else pg_w, label_h).clamp(w, h)
        else
            Rect{};
        const footer_right = if (footer_style != .hidden and h > 52)
            Rect.init(text_x +| text_w -| (if (rtl) pg_w else pct_w), label_y, if (rtl) pg_w else pct_w, label_h).clamp(w, h)
        else
            Rect{};
        const center_x = text_x +| pg_w +| 10;
        const center_w = text_w -| (pg_w *| 2 +| 20);
        const footer_center = if (footer_style == .full and h > 52 and text_w >= 460 and center_w >= 80)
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
            .dogear_zone = dogear_zone,
            .page_rect = page_rect,
            .empty_back_pill = empty_back_pill,
            .empty_open_lib_pill = empty_open_lib_pill,
            .footer_bar = footer_bar,
            .footer_hit = footer_hit,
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

    pub const row_top: u16 = 72;
    pub const row_pitch: u16 = 54;
    pub const row_height: u16 = 48;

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
        const rows_area = Rect.init(drawer.x +| 14, row_top, drawer.w -| 28, h -| (row_top +| 12));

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
        const y_u32: u32 = @as(u32, row_top) + @as(u32, @intCast(index)) * row_pitch;
        if (y_u32 + row_pitch > self.viewport.h -| 12) return null;
        return Rect.init(self.rows_area.x, @intCast(y_u32), self.rows_area.w, row_height);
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

pub const SettingsTab = enum(u8) {
    typography = 0,
    layout = 1,
    display = 2,

    pub fn label(self: SettingsTab) []const u8 {
        return switch (self) {
            .typography => "Typography",
            .layout => "Layout",
            .display => "Display",
        };
    }
};

pub const StepperRow = struct {
    card: Rect = .{},
    label: Rect = .{},
    dec_pill: Rect = .{},
    value: Rect = .{},
    inc_pill: Rect = .{},

    pub fn compute(row: Rect, compact: bool) StepperRow {
        if (row.w < 180 or row.h < 36) return .{};
        const btn_w: u16 = if (compact) 48 else 64;
        const val_w: u16 = if (compact) 84 else 118;
        const gap: u16 = 8;
        const pad_x: u16 = 14;
        const pad_y: u16 = @min(10, row.h / 6);
        const ctrl_h: u16 = row.h -| (pad_y * 2);
        const inc_x = row.right() -| (pad_x +| btn_w);
        const val_x = inc_x -| (gap +| val_w);
        const dec_x = val_x -| (gap +| btn_w);
        const lbl_x = row.x +| pad_x;
        const lbl_w = dec_x -| (lbl_x +| gap);
        return .{
            .card = row,
            .label = Rect.init(lbl_x, row.y +| pad_y, lbl_w, ctrl_h),
            .dec_pill = Rect.init(dec_x, row.y +| pad_y, btn_w, ctrl_h),
            .value = Rect.init(val_x, row.y +| pad_y, val_w, ctrl_h),
            .inc_pill = Rect.init(inc_x, row.y +| pad_y, btn_w, ctrl_h),
        };
    }
};

pub const SettingsLayout = struct {
    viewport: Rect,
    header: Rect,
    back_pill: Rect,
    header_title: Rect,
    tab_bar: Rect,
    tab_pills: [3]Rect,

    // Tab 0: Typography
    typo_label: Rect,
    font_pills: [5]Rect,
    font_size_row: StepperRow,
    bold_row: Rect,
    bold_label: Rect,
    bold_toggle: Rect,
    preview_card: Rect,
    preview_body: Rect,

    // Tab 1: Layout
    margin_preset_card: Rect,
    margin_preset_pills: [3]Rect,
    margin_h_row: StepperRow,
    margin_v_row: StepperRow,
    line_space_row: StepperRow,
    para_gap_row: StepperRow,
    align_card: Rect,
    align_pills: [2]Rect,
    layout_info_card: Rect,

    // Tab 2: Display
    gc16_card: Rect,
    gc16_pills: [5]Rect,
    footer_card: Rect,
    footer_pills: [3]Rect,
    status_bar_row: Rect,
    status_bar_label: Rect,
    status_bar_pills: [2]Rect,
    tap_zone_card: Rect,
    tap_zone_pills: [4]Rect,
    rtl_row: Rect,
    rtl_label: Rect,
    rtl_toggle: Rect,
    frontlight_card: Rect,
    bright_label: Rect,
    bright_slider: Rect,
    bright_hit: Rect,
    bright_val: Rect,
    warm_label: Rect,
    warm_slider: Rect,
    warm_hit: Rect,
    warm_val: Rect,

    pub fn compute(w: u16, h: u16) SettingsLayout {
        const vp = Rect.init(0, 0, w, h);
        const top_s = vp.splitTop(64);
        const compact = w < 640;
        const pad_x: u16 = if (w >= 420) 24 else 12;
        const row_w: u16 = w -| (pad_x * 2);

        const back_w: u16 = @min(128, w / 3);
        const back_pill = Rect.init(16, 12, back_w, @min(40, top_s.top.h -| 12));
        const hdr_tx = back_pill.right() +| 16;
        const header_title = Rect.init(hdr_tx, 14, (w -| 16) -| hdr_tx, 36);

        // 3-Tab navigation bar (y = 64..116).
        const tab_bar = Rect.init(0, 64, w, @min(52, h -| 64));
        const tab_band = Rect.init(pad_x, 72, row_w, @min(36, tab_bar.h -| 14)).clamp(w, h);
        var tab_pills: [3]Rect = @splat(.{});
        for (0..3) |i| {
            tab_pills[i] = tab_band.gridCell(3, 1, @intCast(i), 0, if (compact) 6 else 12, 0);
        }

        const body_y: u16 = 128;

        // Tab 0: Typography (Font Family, Font Size [- +], Bold Contrast, Live Prose Preview).
        const typo_label = Rect.init(pad_x, body_y, row_w, 22).clamp(w, h);
        const font_band = Rect.init(pad_x, body_y +| 28, row_w, 42).clamp(w, h);
        var font_pills: [5]Rect = @splat(.{});
        if (!font_band.isEmpty()) {
            const fgap: u16 = if (compact) 6 else 10;
            const total_gap: u16 = fgap * 4;
            const usable_w: u16 = font_band.w -| total_gap;
            // Content-weighted widths (Serif, Sans, Mono, OpenDyslexic, Mincho) flush to margins.
            const weights = [_]u32{ 16, 15, 16, 34, 19 };
            var fx: u16 = font_band.x;
            for (0..5) |i| {
                const pw: u16 = if (i == 4)
                    font_band.right() -| fx
                else
                    @intCast((@as(u32, usable_w) * weights[i]) / 100);
                font_pills[i] = Rect.init(fx, font_band.y, pw, font_band.h).clamp(w, h);
                fx +|= pw +| fgap;
            }
        }
        const font_size_row = StepperRow.compute(Rect.init(pad_x, body_y +| 84, row_w, 60).clamp(w, h), compact);
        const bold_row = Rect.init(pad_x, body_y +| 156, row_w, 58).clamp(w, h);
        const bold_toggle = if (bold_row.w >= 240)
            Rect.init(bold_row.right() -| 110, bold_row.y +| 7, 96, 44)
        else
            Rect{};
        const bold_label = if (!bold_row.isEmpty())
            Rect.init(bold_row.x +| 14, bold_row.y +| 8, (if (!bold_toggle.isEmpty()) bold_toggle.x else bold_row.right()) -| (bold_row.x +| 24), bold_row.h -| 16)
        else
            Rect{};

        const prev_y: u16 = body_y +| 230;
        const prev_h: u16 = if (h > prev_y + 150) @min(h -| prev_y -| 20, 280) else 0;
        const preview_card = if (prev_h >= 130) Rect.init(pad_x, prev_y, row_w, prev_h) else Rect{};
        const preview_body = if (!preview_card.isEmpty())
            Rect.init(preview_card.x +| 18, preview_card.y +| 50, preview_card.w -| 36, preview_card.h -| 64)
        else
            Rect{};

        // Tab 1: Layout (Margin Presets, H-Margin, V-Margin, Line Spacing, Paragraph Gap, Alignment).
        const margin_preset_card = if (h >= body_y + 84) Rect.init(pad_x, body_y, row_w, 84) else Rect{};
        var margin_preset_pills: [3]Rect = @splat(.{});
        if (!margin_preset_card.isEmpty()) {
            const mp_band = Rect.init(margin_preset_card.x +| 14, margin_preset_card.y +| 34, margin_preset_card.w -| 28, 38);
            for (0..3) |i| {
                margin_preset_pills[i] = mp_band.gridCell(3, 1, @intCast(i), 0, if (compact) 6 else 12, 0);
            }
        }
        const step_y0: u16 = body_y +| 94;
        const step_h: u16 = 58;
        const step_gap: u16 = 10;
        const margin_h_row = StepperRow.compute(Rect.init(pad_x, step_y0, row_w, step_h).clamp(w, h), compact);
        const margin_v_row = StepperRow.compute(Rect.init(pad_x, step_y0 +| (step_h + step_gap), row_w, step_h).clamp(w, h), compact);
        const line_space_row = StepperRow.compute(Rect.init(pad_x, step_y0 +| (step_h + step_gap) * 2, row_w, step_h).clamp(w, h), compact);
        const para_gap_row = StepperRow.compute(Rect.init(pad_x, step_y0 +| (step_h + step_gap) * 3, row_w, step_h).clamp(w, h), compact);

        const align_y: u16 = step_y0 +| (step_h + step_gap) * 4 +| 2;
        const align_card = if (h >= align_y + 88) Rect.init(pad_x, align_y, row_w, 88) else Rect{};
        var align_pills: [2]Rect = @splat(.{});
        if (!align_card.isEmpty()) {
            const a_band = Rect.init(align_card.x +| 14, align_card.y +| 36, align_card.w -| 28, 40);
            for (0..2) |i| {
                align_pills[i] = a_band.gridCell(2, 1, @intCast(i), 0, if (compact) 8 else 14, 0);
            }
        }
        const info_y: u16 = align_y +| 100;
        const layout_info_card = if (h >= info_y + 62) Rect.init(pad_x, info_y, row_w, 60) else Rect{};

        // Tab 2: Display (GC16 Refresh, Footer, Status Bar, Tap Zones, RTL, Frontlight).
        const gc16_card = if (h >= body_y + 86) Rect.init(pad_x, body_y, row_w, 86) else Rect{};
        var gc16_pills: [5]Rect = @splat(.{});
        if (!gc16_card.isEmpty()) {
            const g_band = Rect.init(gc16_card.x +| 14, gc16_card.y +| 36, gc16_card.w -| 28, 38);
            for (0..5) |i| {
                gc16_pills[i] = g_band.gridCell(5, 1, @intCast(i), 0, if (compact) 6 else 10, 0);
            }
        }

        const foot_y: u16 = body_y +| 96;
        const footer_card = if (h >= foot_y + 86) Rect.init(pad_x, foot_y, row_w, 86) else Rect{};
        var footer_pills: [3]Rect = @splat(.{});
        if (!footer_card.isEmpty()) {
            const f_band = Rect.init(footer_card.x +| 14, footer_card.y +| 36, footer_card.w -| 28, 38);
            for (0..3) |i| {
                footer_pills[i] = f_band.gridCell(3, 1, @intCast(i), 0, if (compact) 6 else 12, 0);
            }
        }

        const sb_y: u16 = foot_y +| 96;
        const status_bar_row = if (h >= sb_y + 56) Rect.init(pad_x, sb_y, row_w, 56) else Rect{};
        var status_bar_pills: [2]Rect = @splat(.{});
        var status_bar_label = Rect{};
        if (!status_bar_row.isEmpty()) {
            const pills_w: u16 = if (compact) 184 else 240;
            const s_band = Rect.init(status_bar_row.right() -| (pills_w +| 14), status_bar_row.y +| 9, pills_w, 38);
            for (0..2) |i| {
                status_bar_pills[i] = s_band.gridCell(2, 1, @intCast(i), 0, 8, 0);
            }
            status_bar_label = Rect.init(status_bar_row.x +| 14, status_bar_row.y +| 8, s_band.x -| (status_bar_row.x +| 24), 40);
        }

        const tz_y: u16 = sb_y +| 66;
        const tap_zone_card = if (h >= tz_y + 86) Rect.init(pad_x, tz_y, row_w, 86) else Rect{};
        var tap_zone_pills: [4]Rect = @splat(.{});
        if (!tap_zone_card.isEmpty()) {
            const tz_band = Rect.init(tap_zone_card.x +| 14, tap_zone_card.y +| 36, tap_zone_card.w -| 28, 38);
            for (0..4) |i| {
                tap_zone_pills[i] = tz_band.gridCell(4, 1, @intCast(i), 0, if (compact) 4 else 10, 0);
            }
        }

        const rtl_y: u16 = tz_y +| 96;
        const rtl_row = if (h >= rtl_y + 56) Rect.init(pad_x, rtl_y, row_w, 56) else Rect{};
        const rtl_toggle = if (!rtl_row.isEmpty() and rtl_row.w >= 240)
            Rect.init(rtl_row.right() -| 110, rtl_row.y +| 6, 96, 44)
        else
            Rect{};
        const rtl_label = if (!rtl_row.isEmpty())
            Rect.init(rtl_row.x +| 14, rtl_row.y +| 8, (if (!rtl_toggle.isEmpty()) rtl_toggle.x else rtl_row.right()) -| (rtl_row.x +| 24), 40)
        else
            Rect{};

        const fl_y: u16 = rtl_y +| 66;
        const frontlight_card = if (h >= fl_y + 124) Rect.init(pad_x, fl_y, row_w, 120) else Rect{};
        var bright_label = Rect{};
        var bright_slider = Rect{};
        var bright_hit = Rect{};
        var bright_val = Rect{};
        var warm_label = Rect{};
        var warm_slider = Rect{};
        var warm_hit = Rect{};
        var warm_val = Rect{};
        if (!frontlight_card.isEmpty()) {
            const slider_x: u16 = if (!compact) frontlight_card.x +| 168 else frontlight_card.x +| 132;
            const val_w: u16 = 62;
            const bar_w: u16 = (frontlight_card.right() -| val_w -| 20) -| slider_x;
            const lbl_w: u16 = (slider_x -| 8) -| (frontlight_card.x +| 40);
            if (bar_w >= 40) {
                bright_label = Rect.init(frontlight_card.x +| 40, frontlight_card.y +| 38, lbl_w, 28);
                bright_slider = Rect.init(slider_x, frontlight_card.y +| 38, bar_w, 28);
                bright_hit = Rect.init(slider_x, frontlight_card.y +| 34, bar_w, 36);
                bright_val = Rect.init(slider_x +| bar_w +| 10, frontlight_card.y +| 38, val_w, 28);

                warm_label = Rect.init(frontlight_card.x +| 40, frontlight_card.y +| 78, lbl_w, 28);
                warm_slider = Rect.init(slider_x, frontlight_card.y +| 78, bar_w, 28);
                warm_hit = Rect.init(slider_x, frontlight_card.y +| 74, bar_w, 36);
                warm_val = Rect.init(slider_x +| bar_w +| 10, frontlight_card.y +| 78, val_w, 28);
            }
        }

        return .{
            .viewport = vp,
            .header = top_s.top,
            .back_pill = back_pill,
            .header_title = header_title,
            .tab_bar = tab_bar,
            .tab_pills = tab_pills,
            .typo_label = typo_label,
            .font_pills = font_pills,
            .font_size_row = font_size_row,
            .bold_row = bold_row,
            .bold_label = bold_label,
            .bold_toggle = bold_toggle,
            .preview_card = preview_card,
            .preview_body = preview_body,
            .margin_preset_card = margin_preset_card,
            .margin_preset_pills = margin_preset_pills,
            .margin_h_row = margin_h_row,
            .margin_v_row = margin_v_row,
            .line_space_row = line_space_row,
            .para_gap_row = para_gap_row,
            .align_card = align_card,
            .align_pills = align_pills,
            .layout_info_card = layout_info_card,
            .gc16_card = gc16_card,
            .gc16_pills = gc16_pills,
            .footer_card = footer_card,
            .footer_pills = footer_pills,
            .status_bar_row = status_bar_row,
            .status_bar_label = status_bar_label,
            .status_bar_pills = status_bar_pills,
            .tap_zone_card = tap_zone_card,
            .tap_zone_pills = tap_zone_pills,
            .rtl_row = rtl_row,
            .rtl_label = rtl_label,
            .rtl_toggle = rtl_toggle,
            .frontlight_card = frontlight_card,
            .bright_label = bright_label,
            .bright_slider = bright_slider,
            .bright_hit = bright_hit,
            .bright_val = bright_val,
            .warm_label = warm_label,
            .warm_slider = warm_slider,
            .warm_hit = warm_hit,
            .warm_val = warm_val,
        };
    }
};

pub const BookActionSheetLayout = struct {
    viewport: Rect,
    sheet: Rect,
    header: Rect,
    title: Rect,
    subtitle: Rect,
    action_pills: [4]Rect,
    info_body: Rect,
    close_pill: Rect,

    pub fn compute(w: u16, h: u16, showing_info: bool) BookActionSheetLayout {
        const vp = Rect.init(0, 0, w, h);
        if (w < 160 or h < 240) {
            return .{
                .viewport = vp,
                .sheet = .{},
                .header = .{},
                .title = .{},
                .subtitle = .{},
                .action_pills = @splat(.{}),
                .info_body = .{},
                .close_pill = .{},
            };
        }
        const sw: u16 = @min(w -| 40, 620);
        const sh: u16 = @min(if (showing_info) @as(u16, 360) else @as(u16, 336), h -| 48);
        const sx: u16 = (w -| sw) / 2;
        const sy: u16 = h -| (sh +| 24);
        const sheet = Rect.init(sx, sy, sw, sh).clamp(w, h);
        const header = Rect.init(sheet.x +| 2, sheet.y +| 2, sheet.w -| 4, @min(68, sheet.h / 3));
        const title = Rect.init(header.x +| 18, header.y +| 10, header.w -| 36, 28);
        const subtitle = Rect.init(header.x +| 18, header.y +| 40, header.w -| 36, 22);

        var pills: [4]Rect = @splat(.{});
        var info_body = Rect{};
        var close_pill = Rect{};
        const inner_x = sheet.x +| 18;
        const inner_w = sheet.w -| 36;
        const body_y = header.bottom() +| 14;
        if (!showing_info) {
            const avail_h = sheet.bottom() -| (body_y +| 14);
            const row_gap: u16 = 10;
            const row_h: u16 = @min(48, (avail_h -| row_gap * 3) / 4);
            for (0..4) |i| {
                const py: u16 = body_y +| @as(u16, @intCast(i)) * (row_h +| row_gap);
                if (py +| row_h <= sheet.bottom() -| 8) {
                    pills[i] = Rect.init(inner_x, py, inner_w, row_h);
                }
            }
        } else {
            const btn_h: u16 = 46;
            close_pill = Rect.init(inner_x, sheet.bottom() -| (btn_h +| 16), inner_w, btn_h);
            info_body = Rect.init(inner_x, body_y, inner_w, close_pill.y -| (body_y +| 12));
        }
        return .{
            .viewport = vp,
            .sheet = sheet,
            .header = header,
            .title = title,
            .subtitle = subtitle,
            .action_pills = pills,
            .info_body = info_body,
            .close_pill = close_pill,
        };
    }
};

pub const DictActionBarLayout = struct {
    bar: Rect,
    pills: [3]Rect,

    pub fn compute(popup_bounds: Rect, w: u16, h: u16) DictActionBarLayout {
        if (popup_bounds.w < 120 or popup_bounds.h < 96 or w < 120 or h < 120) {
            return .{ .bar = .{}, .pills = @splat(.{}) };
        }
        const bar_h: u16 = 52;
        const bar_y: u16 = popup_bounds.bottom() -| (bar_h +| 2);
        const bar = Rect.init(popup_bounds.x +| 2, bar_y, popup_bounds.w -| 4, bar_h).clamp(w, h);
        const inner = bar.insetXY(12, 8);
        var pills: [3]Rect = @splat(.{});
        for (0..3) |i| {
            pills[i] = inner.gridCell(3, 1, @intCast(i), 0, 10, 0);
        }
        return .{ .bar = bar, .pills = pills };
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
        try expectDisjointSlice(&.{ lib.home_pill, lib.search_box, lib.view_pill, lib.sort_pill });
        try expectDisjointSlice(&.{ lib.all_tab, lib.epub_tab, lib.cbz_tab });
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

        // 4. Settings sheet layout (all 3 KOReader tabs, no dark mode row).
        const st = SettingsLayout.compute(w, h);
        try expectDisjointSlice(&.{ st.back_pill, st.header_title });
        try expectDisjointSlice(&st.tab_pills);
        try expectDisjointSlice(&.{ st.header, st.tab_bar, st.typo_label, st.font_size_row.card, st.bold_row, st.preview_card });
        try expectDisjointSlice(&st.font_pills);
        try expectDisjointSlice(&.{ st.font_size_row.label, st.font_size_row.dec_pill, st.font_size_row.value, st.font_size_row.inc_pill });
        try expectDisjointSlice(&.{ st.bold_label, st.bold_toggle });
        try expectDisjointSlice(&.{ st.header, st.tab_bar, st.margin_preset_card, st.margin_h_row.card, st.margin_v_row.card, st.line_space_row.card, st.para_gap_row.card, st.align_card, st.layout_info_card });
        try expectDisjointSlice(&st.margin_preset_pills);
        try expectDisjointSlice(&st.align_pills);
        try expectDisjointSlice(&.{ st.header, st.tab_bar, st.gc16_card, st.footer_card, st.status_bar_row, st.tap_zone_card, st.rtl_row, st.frontlight_card });
        try expectDisjointSlice(&st.gc16_pills);
        try expectDisjointSlice(&st.footer_pills);
        try expectDisjointSlice(&st.status_bar_pills);
        try expectDisjointSlice(&st.tap_zone_pills);
        try expectDisjointSlice(&.{ st.bright_label, st.bright_hit, st.bright_val });
        try expectDisjointSlice(&.{ st.warm_label, st.warm_hit, st.warm_val });
        try expectDisjointSlice(&.{ st.bright_hit, st.warm_hit });
        for (st.tab_pills) |r| try expectInside(vp, r);
        for (st.font_pills) |r| try expectInside(vp, r);
        for (st.margin_preset_pills) |r| try expectInside(vp, r);
        for (st.align_pills) |r| try expectInside(vp, r);
        for (st.gc16_pills) |r| try expectInside(vp, r);
        for (st.footer_pills) |r| try expectInside(vp, r);
        for (st.tap_zone_pills) |r| try expectInside(vp, r);

        // Book Action Sheet & Dict Action Bar layouts stay in-bounds & disjoint.
        const bas = BookActionSheetLayout.compute(w, h, false);
        try expectInside(vp, bas.sheet);
        try expectDisjointSlice(&bas.action_pills);
        for (bas.action_pills) |r| try expectInside(bas.sheet, r);
        const bas_info = BookActionSheetLayout.compute(w, h, true);
        try expectInside(vp, bas_info.sheet);
        try expectDisjointSlice(&.{ bas_info.header, bas_info.info_body, bas_info.close_pill });
        const dab = DictActionBarLayout.compute(Rect.init(40, 200, @min(w -| 80, 500), 200), w, h);
        try expectInside(vp, dab.bar);
        try expectDisjointSlice(&dab.pills);

        // Verify full-bleed ReadingLayout height grows when footer & status bar are hidden.
        const rd_full = ReadingLayout.computeWithChrome(w, h, margins, false, true, .full);
        const rd_compact = ReadingLayout.computeWithChrome(w, h, margins, false, true, .compact);
        const rd_hidden = ReadingLayout.computeWithChrome(w, h, margins, false, false, .hidden);
        try std.testing.expect(!rd_full.dogear_zone.isEmpty());
        try std.testing.expect(!rd_full.footer_hit.isEmpty());
        try std.testing.expect(!rd_compact.footer_hit.isEmpty());
        try std.testing.expect(rd_hidden.footer_hit.isEmpty());
        try std.testing.expect(rd_compact.page_rect.h > rd_full.page_rect.h);
        try std.testing.expect(rd_hidden.page_rect.h > rd_compact.page_rect.h);
        try std.testing.expect(rd_hidden.header_title.isEmpty());
        try std.testing.expect(rd_hidden.footer_bar.isEmpty());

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
