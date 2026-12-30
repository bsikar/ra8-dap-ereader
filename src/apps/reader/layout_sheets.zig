//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Secondary sheet, drawer, modal, and search layout geometry extracted from
//! `layout.zig`.

const ui_gfx = @import("ui_gfx");
const annotations_mod = @import("annotations.zig");

const Rect = ui_gfx.Rect;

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

pub const BookActionSheetLayout = struct {
    viewport: Rect,
    sheet: Rect,
    header: Rect,
    title: Rect,
    subtitle: Rect,
    action_pills: [4]Rect,
    info_body: Rect,
    close_pill: Rect,
    confirm_cancel_pill: Rect,
    confirm_delete_pill: Rect,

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
                .confirm_cancel_pill = .{},
                .confirm_delete_pill = .{},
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
        const btn_h: u16 = 46;
        const confirm_band = Rect.init(inner_x, sheet.bottom() -| (btn_h +| 16), inner_w, btn_h);
        const confirm_cancel_pill = confirm_band.gridCell(2, 1, 0, 0, 12, 0);
        const confirm_delete_pill = confirm_band.gridCell(2, 1, 1, 0, 12, 0);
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
            info_body = Rect.init(inner_x, body_y, inner_w, confirm_band.y -| (body_y +| 12));
        } else {
            close_pill = confirm_band;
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
            .confirm_cancel_pill = confirm_cancel_pill,
            .confirm_delete_pill = confirm_delete_pill,
        };
    }
};

pub const DictActionBarLayout = struct {
    bar: Rect,
    pills: [4]Rect,
    color_bar: Rect = .{},
    color_pills: [6]Rect = @splat(.{}),

    /// All 6 `HighlightColor` options (preserving index 1 = `.blue` for existing callers).
    pub const color_choices = [_]annotations_mod.HighlightColor{ .yellow, .blue, .pink, .green, .orange, .underline };

    pub fn compute(popup_bounds: Rect, w: u16, h: u16) DictActionBarLayout {
        if (popup_bounds.w < 120 or popup_bounds.h < 96 or w < 120 or h < 120) {
            return .{ .bar = .{}, .pills = @splat(.{}) };
        }
        const bar_h: u16 = 46;
        const bar_y: u16 = popup_bounds.bottom() -| (bar_h +| 2);
        const bar = Rect.init(popup_bounds.x +| 2, bar_y, popup_bounds.w -| 4, bar_h).clamp(w, h);
        const inner = bar.insetXY(10, 6);
        var pills: [4]Rect = @splat(.{});
        for (0..4) |i| {
            pills[i] = inner.gridCell(4, 1, @intCast(i), 0, 6, 0);
        }

        var color_bar = Rect{};
        var color_pills: [6]Rect = @splat(.{});
        if (popup_bounds.h >= 144 and bar.y >= popup_bounds.y +| 76) {
            const cb_h: u16 = 30;
            color_bar = Rect.init(popup_bounds.x +| 2, bar.y -| cb_h, popup_bounds.w -| 4, cb_h).clamp(w, h);
            const cin = color_bar.insetXY(10, 4);
            for (0..6) |ci| {
                color_pills[ci] = cin.gridCell(6, 1, @intCast(ci), 0, 4, 0);
            }
        }
        return .{ .bar = bar, .pills = pills, .color_bar = color_bar, .color_pills = color_pills };
    }
};

pub const ConflictLayout = struct {
    viewport: Rect,
    modal: Rect,
    header: Rect,
    local_card: Rect,
    remote_card: Rect,
    keep_local_pill: Rect,
    cancel_pill: Rect,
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
                .cancel_pill = .{},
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
        const gap: u16 = if (mw >= 520) 14 else 8;
        const keep_local_pill = btn_band.gridCell(3, 1, 0, 0, gap, 0);
        const cancel_pill = btn_band.gridCell(3, 1, 1, 0, gap, 0);
        const use_remote_pill = btn_band.gridCell(3, 1, 2, 0, gap, 0);

        return .{
            .viewport = vp,
            .modal = modal,
            .header = hdr,
            .local_card = local_card,
            .remote_card = remote_card,
            .keep_local_pill = keep_local_pill,
            .cancel_pill = cancel_pill,
            .use_remote_pill = use_remote_pill,
            .left_half = halves.left,
            .right_half = halves.rest,
        };
    }
};

pub const AnnotationsLayout = struct {
    hdr: DrawerHeaderLayout,
    filter_bar: Rect,
    scope_pill: Rect,
    kind_pills: [4]Rect,
    color_pill: Rect,
    export_bar: Rect,
    export_pills: [3]Rect,
    list_area: Rect,
    scrollbar: Rect,
    footer: Rect,
    prev_pill: Rect,
    page_label: Rect,
    next_pill: Rect,

    pub const row_height: u16 = 82;
    pub const row_pitch: u16 = 90;

    pub fn compute(w: u16, h: u16) AnnotationsLayout {
        const hdr = DrawerHeaderLayout.compute(w, h);
        const bx = hdr.body.x;
        const bw = hdr.body.w;

        // Row 1: Filter chips ([This Book/All Books] [All] [BM] [HL] [Notes] [Color]).
        const fb_h: u16 = 34;
        const filter_bar = if (h >= hdr.header.bottom() + fb_h + 100)
            Rect.init(bx, hdr.header.bottom() +| 8, bw, fb_h).clamp(w, h)
        else
            Rect{};
        var scope_pill = Rect{};
        var kind_pills: [4]Rect = @splat(.{});
        var color_pill = Rect{};
        if (!filter_bar.isEmpty()) {
            const gap: u16 = if (w < 640) 4 else 8;
            const scope_w: u16 = @min(@max(bw / 5, 92), 132);
            const col_w: u16 = if (w >= 540) @min(82, bw / 7) else 0;
            scope_pill = Rect.init(filter_bar.x, filter_bar.y, scope_w, fb_h);
            const kind_x = scope_pill.right() +| gap;
            const kind_right = if (col_w > 0) filter_bar.right() -| (col_w +| gap) else filter_bar.right();
            if (col_w > 0) {
                color_pill = Rect.init(filter_bar.right() -| col_w, filter_bar.y, col_w, fb_h);
            }
            if (kind_right > kind_x + 40) {
                const kind_band = Rect.init(kind_x, filter_bar.y, kind_right -| kind_x, fb_h);
                for (0..4) |i| {
                    kind_pills[i] = kind_band.gridCell(4, 1, @intCast(i), 0, gap, 0);
                }
            }
        }

        // Row 2: Export action toolbar ([Export MD] [Export JSON] [Export All]).
        const eb_h: u16 = 32;
        const eb_y = if (!filter_bar.isEmpty()) filter_bar.bottom() +| 6 else hdr.header.bottom() +| 8;
        const export_bar = if (h >= eb_y + eb_h + 90)
            Rect.init(bx, eb_y, bw, eb_h).clamp(w, h)
        else
            Rect{};
        var export_pills: [3]Rect = @splat(.{});
        if (!export_bar.isEmpty()) {
            const egap: u16 = if (w < 640) 6 else 10;
            for (0..3) |i| {
                export_pills[i] = export_bar.gridCell(3, 1, @intCast(i), 0, egap, 0);
            }
        }

        const foot_h: u16 = 52;
        const list_top = if (!export_bar.isEmpty()) export_bar.bottom() +| 10 else if (!filter_bar.isEmpty()) filter_bar.bottom() +| 10 else hdr.body.y;
        const footer = if (h > list_top + foot_h + 40)
            Rect.init(0, h -| foot_h, w, foot_h)
        else
            Rect{};
        var prev_pill = Rect{};
        var page_label = Rect{};
        var next_pill = Rect{};
        if (!footer.isEmpty()) {
            const fin = footer.insetXY(16, 8);
            const bw_p: u16 = @min(108, fin.w / 3);
            const gap: u16 = 8;
            prev_pill = Rect.init(fin.x, fin.y, bw_p, fin.h);
            next_pill = Rect.init(fin.right() -| bw_p, fin.y, bw_p, fin.h);
            const lx = prev_pill.right() +| gap;
            page_label = Rect.init(lx, fin.y, next_pill.x -| (lx +| gap), fin.h);
        }
        const list_bot = if (!footer.isEmpty()) footer.y -| 8 else h -| 12;
        const list_h = list_bot -| list_top;
        const list_area = Rect.init(bx, list_top, bw -| 14, list_h);
        const scrollbar = if (w >= 120 and list_h >= 40)
            Rect.init(w -| 14, list_top, 6, list_h)
        else
            Rect{};
        return .{
            .hdr = hdr,
            .filter_bar = filter_bar,
            .scope_pill = scope_pill,
            .kind_pills = kind_pills,
            .color_pill = color_pill,
            .export_bar = export_bar,
            .export_pills = export_pills,
            .list_area = list_area,
            .scrollbar = scrollbar,
            .footer = footer,
            .prev_pill = prev_pill,
            .page_label = page_label,
            .next_pill = next_pill,
        };
    }

    pub fn rowsPerPage(self: AnnotationsLayout) usize {
        if (self.list_area.h < row_height) return 1;
        return @max(@as(usize, self.list_area.h / row_pitch), 1);
    }

    pub fn rowRect(self: AnnotationsLayout, slot: usize) ?Rect {
        const y_u32: u32 = @as(u32, self.list_area.y) + @as(u32, @intCast(slot)) * row_pitch;
        if (y_u32 + row_height > @as(u32, self.list_area.y) + self.list_area.h) return null;
        return Rect.init(self.list_area.x, @intCast(y_u32), self.list_area.w, row_height);
    }

    pub fn deletePillRect(row: Rect) Rect {
        if (row.w < 140 or row.h < 40) return .{};
        const dw: u16 = 62;
        const dh: u16 = 34;
        return Rect.init(row.right() -| (dw +| 10), row.y +| (row.h -| dh) / 2, dw, dh);
    }

    pub fn editPillRect(row: Rect) Rect {
        const del = deletePillRect(row);
        if (del.isEmpty() or row.w < 230) return .{};
        const ew: u16 = 62;
        const eh: u16 = 34;
        return Rect.init(del.x -| (ew +| 6), row.y +| (row.h -| eh) / 2, ew, eh);
    }
};

pub const SyncLayout = struct {
    hdr: DrawerHeaderLayout,
    lan_card: Rect,
    lan_btn: Rect,
    usb_card: Rect,
    kosync_btn: Rect,
    rescan_btn: Rect,
    opds_header: Rect,
    opds_refresh_btn: Rect,
    opds_list: Rect,

    pub fn compute(w: u16, h: u16, lan_active: bool) SyncLayout {
        const hdr = DrawerHeaderLayout.compute(w, h);
        const bx = hdr.body.x;
        const bw = hdr.body.w;
        var y = hdr.body.y;

        const lan_h: u16 = if (lan_active) 104 else 72;
        const lan_card = Rect.init(bx, y, bw, lan_h).clamp(w, h);
        const lan_btn_w: u16 = @min(176, bw / 2);
        const lan_btn = if (lan_card.w >= 200)
            Rect.init(lan_card.right() -| (lan_btn_w +| 12), lan_card.y +| 14, lan_btn_w, 36)
        else
            Rect{};
        y +|= lan_h +| 14;

        const usb_h: u16 = 112;
        const usb_card = if (h > y + usb_h) Rect.init(bx, y, bw, usb_h) else Rect{};
        var kosync_btn = Rect{};
        var rescan_btn = Rect{};
        if (!usb_card.isEmpty()) {
            const btn_band = Rect.init(usb_card.x +| 14, usb_card.bottom() -| 48, usb_card.w -| 28, 36);
            kosync_btn = btn_band.gridCell(2, 1, 0, 0, 12, 0);
            rescan_btn = btn_band.gridCell(2, 1, 1, 0, 12, 0);
        }
        y +|= usb_h +| 16;

        const opds_hdr_h: u16 = 38;
        const opds_header = if (h > y + opds_hdr_h) Rect.init(bx, y, bw, opds_hdr_h) else Rect{};
        const ref_w: u16 = @min(156, bw / 2);
        const opds_refresh_btn = if (!opds_header.isEmpty() and bw >= 200)
            Rect.init(opds_header.right() -| ref_w, opds_header.y +| 2, ref_w, 34)
        else
            Rect{};
        y +|= opds_hdr_h +| 12;

        const opds_list = if (h > y + 20) Rect.init(bx, y, bw, h -| (y +| 16)) else Rect{};
        return .{
            .hdr = hdr,
            .lan_card = lan_card,
            .lan_btn = lan_btn,
            .usb_card = usb_card,
            .kosync_btn = kosync_btn,
            .rescan_btn = rescan_btn,
            .opds_header = opds_header,
            .opds_refresh_btn = opds_refresh_btn,
            .opds_list = opds_list,
        };
    }
};

pub const InBookSearchLayout = struct {
    hdr: DrawerHeaderLayout,
    query_bar: Rect,
    query_box: Rect,
    prev_match_pill: Rect,
    next_match_pill: Rect,
    list_area: Rect,
    scrollbar: Rect,
    footer: Rect,
    prev_page_pill: Rect,
    page_label: Rect,
    next_page_pill: Rect,

    pub const row_height: u16 = 66;
    pub const row_pitch: u16 = 72;

    pub fn compute(w: u16, h: u16, keyboard_open: bool) InBookSearchLayout {
        const hdr = DrawerHeaderLayout.compute(w, h);
        const bx = hdr.body.x;
        const bw = hdr.body.w;
        const qb_h: u16 = 44;
        const query_bar = Rect.init(bx, hdr.header.bottom() +| 10, bw, qb_h).clamp(w, h);
        const nav_w: u16 = if (w < 640) 64 else 88;
        const gap: u16 = 8;
        var next_match_pill = Rect{};
        var prev_match_pill = Rect{};
        var query_box = query_bar;
        if (query_bar.w >= nav_w * 2 + gap * 2 + 120) {
            next_match_pill = Rect.init(query_bar.right() -| nav_w, query_bar.y, nav_w, qb_h);
            prev_match_pill = Rect.init(next_match_pill.x -| (nav_w +| gap), query_bar.y, nav_w, qb_h);
            query_box = Rect.init(query_bar.x, query_bar.y, prev_match_pill.x -| (query_bar.x +| gap), qb_h);
        }

        const kb_top: u16 = if (keyboard_open) ui_gfx.keyboard.KeyboardState.defaultBoundsFor(w, h).y else h;
        const foot_h: u16 = if (keyboard_open) 0 else 52;
        const footer = if (!keyboard_open and h > query_bar.bottom() + foot_h + 40)
            Rect.init(0, h -| foot_h, w, foot_h)
        else
            Rect{};
        var prev_page_pill = Rect{};
        var page_label = Rect{};
        var next_page_pill = Rect{};
        if (!footer.isEmpty()) {
            const fin = footer.insetXY(16, 8);
            const pbw: u16 = @min(108, fin.w / 3);
            prev_page_pill = Rect.init(fin.x, fin.y, pbw, fin.h);
            next_page_pill = Rect.init(fin.right() -| pbw, fin.y, pbw, fin.h);
            const lx = prev_page_pill.right() +| 8;
            page_label = Rect.init(lx, fin.y, next_page_pill.x -| (lx +| 8), fin.h);
        }

        const list_top = query_bar.bottom() +| 10;
        const list_bot = if (!footer.isEmpty()) footer.y -| 8 else kb_top -| 8;
        const list_h = list_bot -| list_top;
        const list_area = Rect.init(bx, list_top, bw -| 14, list_h);
        const scrollbar = if (w >= 120 and list_h >= 40)
            Rect.init(w -| 14, list_top, 6, list_h)
        else
            Rect{};

        return .{
            .hdr = hdr,
            .query_bar = query_bar,
            .query_box = query_box,
            .prev_match_pill = prev_match_pill,
            .next_match_pill = next_match_pill,
            .list_area = list_area,
            .scrollbar = scrollbar,
            .footer = footer,
            .prev_page_pill = prev_page_pill,
            .page_label = page_label,
            .next_page_pill = next_page_pill,
        };
    }

    pub fn rowsPerPage(self: InBookSearchLayout) usize {
        if (self.list_area.h < row_height) return 1;
        return @max(@as(usize, self.list_area.h / row_pitch), 1);
    }

    pub fn rowRect(self: InBookSearchLayout, slot: usize) ?Rect {
        const y_u32: u32 = @as(u32, self.list_area.y) + @as(u32, @intCast(slot)) * row_pitch;
        if (y_u32 + row_height > @as(u32, self.list_area.y) + self.list_area.h) return null;
        return Rect.init(self.list_area.x, @intCast(y_u32), self.list_area.w, row_height);
    }
};
