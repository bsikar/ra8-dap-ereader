//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth responsive geometry (`Layout.compute`) shared by both
//! `src/apps/files/render.zig` and `src/apps/files/interaction.zig`.
//! Guarantees >= 84 px generous list rows, crisp non-overlapping controls,
//! and clean scaling from `1072x1408` E-Paper down to `480x800` compact
//! and narrow fault-injection canvases.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const files_app = @import("app.zig");

pub const Rect = ui_gfx.Rect;
pub const Theme = ui_gfx.Theme;

pub const max_visible_rows: usize = 10;
pub const max_move_visible_rows: usize = 6;
pub const min_list_row_h: u16 = 84;
pub const keypad_rows: usize = 4;
pub const keypad_cols: usize = 10;

pub const keypad_chars = [keypad_rows][keypad_cols]u8{
    .{ '1', '2', '3', '4', '5', '6', '7', '8', '9', '0' },
    .{ 'Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P' },
    .{ 'A', 'S', 'D', 'F', 'G', 'H', 'J', 'K', 'L', '_' },
    .{ 'Z', 'X', 'C', 'V', 'B', 'N', 'M', '-', '.', ' ' },
};

pub const RowLayout = struct {
    card: Rect = .{},
    tap_body: Rect = .{},
    icon_rect: Rect = .{},
    name_rect: Rect = .{},
    meta_rect: Rect = .{},
    size_rect: Rect = .{},
    action_btn: Rect = .{},
    checkbox_rect: Rect = .{},
    bulk_icon_rect: Rect = .{},
    bulk_name_rect: Rect = .{},
    bulk_meta_rect: Rect = .{},
    bulk_size_rect: Rect = .{},
};

pub const Layout = struct {
    root: Rect = .{},
    compact: bool = false,

    // Top chrome: Header + Breadcrumb + Quick-jump chips
    header_bar: Rect = .{},
    header_back_pill: Rect = .{},
    header_title: Rect = .{},
    header_new_pill: Rect = .{},
    header_sort_pill: Rect = .{},

    breadcrumb_bar: Rect = .{},
    breadcrumb_path: Rect = .{},
    breadcrumb_select_pill: Rect = .{},
    breadcrumb_up_pill: Rect = .{},

    quick_jump_bar: Rect = .{},
    quick_jump_chips: [files_app.QuickJump.all.len]Rect = @splat(.{}),

    // Main file list and bottom pagination
    list_area: Rect = .{},
    rows: [max_visible_rows]RowLayout = @splat(.{}),
    visible_row_count: usize = 0,
    empty_card: Rect = .{},

    footer_bar: Rect = .{},
    footer_prev_pill: Rect = .{},
    footer_page_label: Rect = .{},
    footer_next_pill: Rect = .{},

    // Bulk Action Bar (replaces pagination controls in footer_bar while in bulk_mode)
    bulk_all_btn: Rect = .{},
    bulk_move_btn: Rect = .{},
    bulk_opt_btn: Rect = .{},
    bulk_delete_btn: Rect = .{},
    bulk_done_btn: Rect = .{},

    toast_rect: Rect = .{},

    // Action Sheet modal (standard 6-btn): [OPEN/ENTER, RENAME, MOVE, DELETE, INFO, CANCEL]
    // Visually ordered: Open Folder, Rename, Move, Info | divider | Delete | +12px | Cancel
    sheet_card: Rect = .{},
    sheet_title: Rect = .{},
    sheet_subtitle: Rect = .{},
    sheet_divider_y: u16 = 0,
    sheet_btns: [6]Rect = @splat(.{}),

    // Optimizable book Action Sheet modal (7-btn): indices 0..5 match sheet_btns, [6] = Optimize (.RBOOK)
    sheet_opt_card: Rect = .{},
    sheet_opt_title: Rect = .{},
    sheet_opt_subtitle: Rect = .{},
    sheet_opt_divider_y: u16 = 0,
    sheet_opt_btns: [7]Rect = @splat(.{}),

    // Item Info modal
    info_card: Rect = .{},
    info_title: Rect = .{},
    info_rows: [4]Rect = @splat(.{}),
    info_close_btn: Rect = .{},

    // Rename / New Folder input modal + compact touch keypad
    input_card: Rect = .{},
    input_title: Rect = .{},
    input_field: Rect = .{},
    keypad_keys: [keypad_rows][keypad_cols]Rect = @splat(@splat(.{})),
    input_clear_btn: Rect = .{},
    input_del_btn: Rect = .{},
    input_cancel_btn: Rect = .{},
    input_confirm_btn: Rect = .{},

    // Move Folder Picker modal
    move_card: Rect = .{},
    move_title: Rect = .{},
    move_subtitle: Rect = .{},
    move_rows: [max_move_visible_rows]Rect = @splat(.{}),
    move_visible_count: usize = 0,
    move_prev_btn: Rect = .{},
    move_page_label: Rect = .{},
    move_next_btn: Rect = .{},
    move_cancel_btn: Rect = .{},
    move_confirm_btn: Rect = .{},

    // Delete Confirmation modal
    delete_card: Rect = .{},
    delete_title: Rect = .{},
    delete_target_rect: Rect = .{},
    delete_warn_rect: Rect = .{},
    delete_cancel_btn: Rect = .{},
    delete_confirm_btn: Rect = .{},

    // Destructive Optimize (.RBOOK) Confirmation modal
    opt_card: Rect = .{},
    opt_title: Rect = .{},
    opt_target_rect: Rect = .{},
    opt_warn_rect: Rect = .{},
    opt_safe_rect: Rect = .{},
    opt_cancel_btn: Rect = .{},
    opt_confirm_btn: Rect = .{},

    pub fn compute(w: u16, h: u16, theme: *const Theme) Layout {
        var lo = Layout{
            .root = Rect.init(0, 0, w, h),
            .compact = w < 640,
        };
        if (w == 0 or h == 0) return lo;

        const pad: u16 = if (lo.compact) @min(@as(u16, 16), w / 16) else @min(theme.pad_screen, @max(w / 24, 12));
        const hdr_h: u16 = @min(h, if (lo.compact) @as(u16, 64) else 72);
        const bc_h: u16 = if (h >= 180) (if (lo.compact) @as(u16, 50) else 56) else 0;
        const qj_h: u16 = if (h >= 240) (if (lo.compact) @as(u16, 54) else 60) else 0;
        const foot_h: u16 = if (h >= 300) (if (lo.compact) @as(u16, 62) else 72) else 0;

        // 1. Primary vertical stack
        const s_hdr = lo.root.splitTop(hdr_h);
        lo.header_bar = s_hdr.top;
        const s_bc = s_hdr.rest.splitTop(bc_h);
        lo.breadcrumb_bar = s_bc.top;
        const s_qj = s_bc.rest.splitTop(qj_h);
        lo.quick_jump_bar = s_qj.top;
        const s_foot = s_qj.rest.splitBottom(foot_h);
        lo.footer_bar = s_foot.bottom;
        lo.list_area = s_foot.rest;

        // 2. Header bar controls: Back | Files | New | Sort: Name
        if (lo.header_bar.h >= 48 and w >= 220) {
            const pill_h: u16 = if (lo.compact) 36 else 40;
            const pill_y: u16 = lo.header_bar.y +| (lo.header_bar.h -| pill_h) / 2;
            const gap: u16 = if (lo.compact) 8 else 12;

            const back_w: u16 = if (lo.compact) @min(@as(u16, 94), w / 4) else @min(@as(u16, 136), w / 5);
            const sort_w: u16 = if (lo.compact) @min(@as(u16, 108), w / 4) else @min(@as(u16, 178), w / 4);
            const new_w: u16 = if (lo.compact) @min(@as(u16, 74), w / 5) else @min(@as(u16, 108), w / 6);

            lo.header_back_pill = Rect.init(pad, pill_y, back_w, pill_h);
            lo.header_sort_pill = Rect.init(w -| pad -| sort_w, pill_y, sort_w, pill_h);
            const new_x = lo.header_sort_pill.x -| gap -| new_w;
            if (new_x > lo.header_back_pill.right() +| gap) {
                lo.header_new_pill = Rect.init(new_x, pill_y, new_w, pill_h);
            }
            const title_l = lo.header_back_pill.right() +| (if (lo.compact) @as(u16, 10) else 16);
            const title_r = if (!lo.header_new_pill.isEmpty())
                lo.header_new_pill.x -| gap
            else
                lo.header_sort_pill.x -| gap;
            if (title_r > title_l + 40) {
                lo.header_title = Rect.init(title_l, lo.header_bar.y, title_r - title_l, lo.header_bar.h);
            }
        }

        // 3. Breadcrumb bar: path (left) + Select pill + Up pill (right)
        if (!lo.breadcrumb_bar.isEmpty() and w >= 180) {
            const pill_h: u16 = if (lo.compact) 36 else 40;
            const pill_y: u16 = lo.breadcrumb_bar.y +| (lo.breadcrumb_bar.h -| pill_h) / 2;
            const gap: u16 = if (lo.compact) 8 else 12;
            const up_w: u16 = if (lo.compact) 78 else 104;
            const sel_w: u16 = if (lo.compact) 88 else 120;
            lo.breadcrumb_up_pill = Rect.init(w -| pad -| up_w, pill_y, up_w, pill_h);
            const sel_x = lo.breadcrumb_up_pill.x -| gap -| sel_w;
            if (sel_x > pad +| 56) {
                lo.breadcrumb_select_pill = Rect.init(sel_x, pill_y, sel_w, pill_h);
            }
            const path_right = if (!lo.breadcrumb_select_pill.isEmpty())
                lo.breadcrumb_select_pill.x -| gap
            else
                lo.breadcrumb_up_pill.x -| gap;
            if (path_right > pad +| 48) {
                lo.breadcrumb_path = Rect.init(pad, lo.breadcrumb_bar.y, path_right - pad, lo.breadcrumb_bar.h);
            }
        }

        // 4. Quick-jump chips bar: Root, Books, Music, Photos, Apps
        if (!lo.quick_jump_bar.isEmpty() and w >= 220) {
            const chip_gap: u16 = if (lo.compact) 6 else 12;
            const chip_h: u16 = if (lo.compact) 36 else 40;
            const chip_y: u16 = lo.quick_jump_bar.y +| (lo.quick_jump_bar.h -| chip_h) / 2;
            const bar_inner = Rect.init(pad, chip_y, w -| pad * 2, chip_h);
            if (bar_inner.w >= 160) {
                for (0..files_app.QuickJump.all.len) |idx| {
                    lo.quick_jump_chips[idx] = bar_inner.gridCell(files_app.QuickJump.all.len, 1, @intCast(idx), 0, chip_gap, 0);
                }
            }
        }

        // 5. File list rows (always >= 84 px tall when space permits)
        if (!lo.list_area.isEmpty() and w >= 160) {
            const pad_y: u16 = if (lo.compact) 10 else 16;
            const inner = lo.list_area.insetXY(pad, pad_y);
            const row_h: u16 = if (lo.compact) 86 else 94;
            const row_gap: u16 = if (lo.compact) 8 else 10;

            if (inner.w >= 120 and inner.h >= row_h) {
                const fit = @min(max_visible_rows, @as(usize, (inner.h +| row_gap) / (row_h +| row_gap)));
                lo.visible_row_count = fit;
                for (0..fit) |i| {
                    const ry: u16 = inner.y +| @as(u16, @intCast(i)) *| (row_h +| row_gap);
                    const card = Rect.init(inner.x, ry, inner.w, row_h);
                    lo.rows[i] = computeRowLayout(card, lo.compact);
                }
            }

            // Empty / No-SD state centered card
            if (inner.w >= 160 and inner.h >= 120) {
                const ew: u16 = @min(@as(u16, 560), inner.w);
                const eh: u16 = @min(@as(u16, 220), inner.h);
                lo.empty_card = Rect.init(
                    inner.x +| (inner.w -| ew) / 2,
                    inner.y +| (inner.h -| eh) / 3,
                    ew,
                    eh,
                );
            }
        }

        // 6. Bottom pagination bar (standard) & Bulk Action Bar (bulk_mode, >= 44px tall)
        if (!lo.footer_bar.isEmpty() and w >= 200) {
            const pill_h: u16 = if (lo.compact) 40 else 46;
            const pill_y: u16 = lo.footer_bar.y +| (lo.footer_bar.h -| pill_h) / 2;
            const btn_w: u16 = if (lo.compact) @min(@as(u16, 108), w / 4) else @min(@as(u16, 160), w / 4);
            lo.footer_prev_pill = Rect.init(pad, pill_y, btn_w, pill_h);
            lo.footer_next_pill = Rect.init(w -| pad -| btn_w, pill_y, btn_w, pill_h);
            const lbl_l = lo.footer_prev_pill.right() +| 8;
            const lbl_r = lo.footer_next_pill.x -| 8;
            if (lbl_r > lbl_l + 40) {
                lo.footer_page_label = Rect.init(lbl_l, lo.footer_bar.y, lbl_r - lbl_l, lo.footer_bar.h);
            }

            const bulk_h: u16 = @min(lo.footer_bar.h -| 4, if (lo.compact) @as(u16, 44) else 48);
            const bulk_y: u16 = lo.footer_bar.y +| (lo.footer_bar.h -| bulk_h) / 2;
            const bulk_gap: u16 = if (lo.compact) 6 else 12;
            const inner_w: u16 = w -| pad * 2;
            if (inner_w >= bulk_gap * 4 + 120) {
                const avail: u16 = inner_w -| bulk_gap * 4;
                const w_all: u16 = avail * 14 / 100;
                const w_move: u16 = avail * 20 / 100;
                const w_opt: u16 = avail * 28 / 100;
                const w_del: u16 = avail * 21 / 100;
                const w_done: u16 = avail -| w_all -| w_move -| w_opt -| w_del;
                var bx: u16 = pad;
                lo.bulk_all_btn = Rect.init(bx, bulk_y, w_all, bulk_h);
                bx = lo.bulk_all_btn.right() +| bulk_gap;
                lo.bulk_move_btn = Rect.init(bx, bulk_y, w_move, bulk_h);
                bx = lo.bulk_move_btn.right() +| bulk_gap;
                lo.bulk_opt_btn = Rect.init(bx, bulk_y, w_opt, bulk_h);
                bx = lo.bulk_opt_btn.right() +| bulk_gap;
                lo.bulk_delete_btn = Rect.init(bx, bulk_y, w_del, bulk_h);
                bx = lo.bulk_delete_btn.right() +| bulk_gap;
                lo.bulk_done_btn = Rect.init(bx, bulk_y, w_done, bulk_h);
            }
        }

        // 7. Floating toast banner (above footer, strictly inside root)
        if (w >= 200 and h >= 200) {
            const tw: u16 = @min(@as(u16, 480), w -| 40);
            const th: u16 = 46;
            const ty: u16 = if (!lo.footer_bar.isEmpty())
                lo.footer_bar.y -| th -| 14
            else
                h -| th -| 16;
            lo.toast_rect = Rect.init((w -| tw) / 2, ty, tw, th);
        }

        // 8. Modals (all strictly inside root)
        computeActionSheet(&lo, w, h);
        computeOptimizeActionSheet(&lo, w, h);
        computeInfoModal(&lo, w, h);
        computeTextInputModal(&lo, w, h);
        computeMoveModal(&lo, w, h);
        computeDeleteModal(&lo, w, h);
        computeOptimizeModal(&lo, w, h);

        return lo;
    }

    fn computeRowLayout(card: Rect, compact: bool) RowLayout {
        var r = RowLayout{ .card = card };
        const btn_w: u16 = if (compact) 54 else 68;
        const btn_h: u16 = if (compact) 46 else 50;
        const btn_pad: u16 = if (compact) 10 else 16;
        r.action_btn = Rect.init(
            card.right() -| btn_pad -| btn_w,
            card.y +| (card.h -| btn_h) / 2,
            btn_w,
            btn_h,
        );
        const body_w = r.action_btn.x -| card.x -| 8;
        r.tap_body = Rect.init(card.x, card.y, body_w, card.h);

        const icon_sz: u16 = if (compact) 36 else 44;
        const icon_pad: u16 = if (compact) 12 else 18;
        r.icon_rect = Rect.init(
            card.x +| icon_pad,
            card.y +| (card.h -| icon_sz) / 2,
            icon_sz,
            icon_sz,
        );

        const text_x = r.icon_rect.right() +| (if (compact) @as(u16, 12) else 16);
        const size_w: u16 = if (compact) 0 else if (body_w > 340) 124 else 0;
        if (size_w > 0) {
            r.size_rect = Rect.init(r.tap_body.right() -| size_w -| 8, card.y, size_w, card.h);
        }
        const text_right = if (!r.size_rect.isEmpty()) r.size_rect.x -| 10 else r.tap_body.right() -| 6;
        if (text_right > text_x + 40) {
            const text_w = text_right - text_x;
            const top_h: u16 = card.h * 54 / 100;
            r.name_rect = Rect.init(text_x, card.y +| 8, text_w, top_h -| 8);
            r.meta_rect = Rect.init(text_x, card.y +| top_h, text_w, card.h -| top_h -| 8);
        }

        // Bulk-mode sub-rects: crisp left checkbox + icon + name/meta + optional right size (no `...` btn)
        const cb_sz: u16 = if (compact) 26 else 32;
        const cb_pad: u16 = if (compact) 12 else 18;
        r.checkbox_rect = Rect.init(card.x +| cb_pad, card.y +| (card.h -| cb_sz) / 2, cb_sz, cb_sz);
        const b_icon_sz: u16 = if (compact) 32 else 40;
        const b_icon_x: u16 = r.checkbox_rect.right() +| (if (compact) @as(u16, 10) else 14);
        r.bulk_icon_rect = Rect.init(b_icon_x, card.y +| (card.h -| b_icon_sz) / 2, b_icon_sz, b_icon_sz);
        const b_text_x: u16 = r.bulk_icon_rect.right() +| (if (compact) @as(u16, 10) else 14);
        const b_size_w: u16 = if (compact) 0 else if (card.w > 420) 124 else 0;
        if (b_size_w > 0) {
            r.bulk_size_rect = Rect.init(card.right() -| b_size_w -| 18, card.y, b_size_w, card.h);
        }
        const b_text_right: u16 = if (!r.bulk_size_rect.isEmpty()) r.bulk_size_rect.x -| 12 else card.right() -| 14;
        if (b_text_right > b_text_x + 40) {
            const b_text_w = b_text_right - b_text_x;
            const top_h: u16 = card.h * 54 / 100;
            r.bulk_name_rect = Rect.init(b_text_x, card.y +| 8, b_text_w, top_h -| 8);
            r.bulk_meta_rect = Rect.init(b_text_x, card.y +| top_h, b_text_w, card.h -| top_h -| 8);
        }
        return r;
    }

    fn computeActionSheet(lo: *Layout, w: u16, h: u16) void {
        if (w < 200 or h < 280) return;
        const mw: u16 = @min(@as(u16, 620), w -| 40);
        const btn_h: u16 = if (lo.compact) 46 else 56;
        const gap: u16 = if (lo.compact) 8 else 10;
        const div_extra: u16 = if (lo.compact) 12 else 18;
        const cancel_extra: u16 = 12;
        const pad_x: u16 = if (lo.compact) 18 else 28;
        const hdr_h: u16 = if (lo.compact) 68 else 80;
        const mh: u16 = @min(hdr_h +| 6 * btn_h +| 5 * gap +| div_extra +| cancel_extra +| 28, h -| 32);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        lo.sheet_card = Rect.init(mx, my, mw, mh);
        lo.sheet_title = Rect.init(mx +| pad_x, my +| 14, mw -| pad_x * 2, 32);
        lo.sheet_subtitle = Rect.init(mx +| pad_x, my +| 46, mw -| pad_x * 2, 24);

        const list_top = my +| hdr_h;
        const avail_h = (my +| mh) -| list_top -| 16;
        const total_gaps = 5 * gap +| div_extra +| cancel_extra;
        const eff_btn_h: u16 = @min(btn_h, (avail_h -| total_gaps) / 6);
        if (eff_btn_h >= 24) {
            // Visual order: Open [0], Rename [1], Move [2], Info [4] | divider | Delete [3] | +12px | Cancel [5]
            const visual_order = [6]usize{ 0, 1, 2, 4, 3, 5 };
            var cur_y: u16 = list_top;
            for (visual_order, 0..) |btn_idx, slot| {
                if (slot == 4) {
                    lo.sheet_divider_y = cur_y +| (div_extra / 2);
                    cur_y = cur_y +| div_extra;
                } else if (slot == 5) {
                    cur_y = cur_y +| cancel_extra;
                }
                lo.sheet_btns[btn_idx] = Rect.init(mx +| pad_x, cur_y, mw -| pad_x * 2, eff_btn_h);
                cur_y = cur_y +| eff_btn_h +| gap;
            }
        }
    }

    fn computeOptimizeActionSheet(lo: *Layout, w: u16, h: u16) void {
        if (w < 200 or h < 320) return;
        const mw: u16 = @min(@as(u16, 620), w -| 40);
        const btn_h: u16 = if (lo.compact) 46 else 56;
        const gap: u16 = if (lo.compact) 8 else 10;
        const div_extra: u16 = if (lo.compact) 12 else 18;
        const cancel_extra: u16 = 12;
        const pad_x: u16 = if (lo.compact) 18 else 28;
        const hdr_h: u16 = if (lo.compact) 68 else 80;
        const mh: u16 = @min(hdr_h +| 7 * btn_h +| 6 * gap +| div_extra +| cancel_extra +| 28, h -| 32);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        lo.sheet_opt_card = Rect.init(mx, my, mw, mh);
        lo.sheet_opt_title = Rect.init(mx +| pad_x, my +| 14, mw -| pad_x * 2, 32);
        lo.sheet_opt_subtitle = Rect.init(mx +| pad_x, my +| 46, mw -| pad_x * 2, 24);

        const list_top = my +| hdr_h;
        const avail_h = (my +| mh) -| list_top -| 16;
        const total_gaps = 6 * gap +| div_extra +| cancel_extra;
        const eff_btn_h: u16 = @min(btn_h, (avail_h -| total_gaps) / 7);
        if (eff_btn_h >= 24) {
            // Visual order: Open [0], Optimize (.RBOOK) [6], Rename [1], Move [2], Info [4] | divider | Delete [3] | +12px | Cancel [5]
            const visual_order = [7]usize{ 0, 6, 1, 2, 4, 3, 5 };
            var cur_y: u16 = list_top;
            for (visual_order, 0..) |btn_idx, slot| {
                if (slot == 5) {
                    lo.sheet_opt_divider_y = cur_y +| (div_extra / 2);
                    cur_y = cur_y +| div_extra;
                } else if (slot == 6) {
                    cur_y = cur_y +| cancel_extra;
                }
                lo.sheet_opt_btns[btn_idx] = Rect.init(mx +| pad_x, cur_y, mw -| pad_x * 2, eff_btn_h);
                cur_y = cur_y +| eff_btn_h +| gap;
            }
        }
    }

    fn computeInfoModal(lo: *Layout, w: u16, h: u16) void {
        if (w < 200 or h < 260) return;
        const mw: u16 = @min(@as(u16, 640), w -| 40);
        const mh: u16 = @min(if (lo.compact) @as(u16, 300) else 348, h -| 36);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const pad_x: u16 = if (lo.compact) 18 else 28;
        lo.info_card = Rect.init(mx, my, mw, mh);

        const inner = lo.info_card.insetXY(pad_x, 20);
        const s_title = inner.splitTop(38);
        lo.info_title = s_title.top;
        const btn_h: u16 = if (lo.compact) 46 else 52;
        const s_bot = s_title.rest.splitBottom(btn_h);
        lo.info_close_btn = s_bot.bottom;

        const body = s_bot.rest.insetXY(0, 10);
        const gap: u16 = 6;
        const row_h: u16 = (body.h -| 3 * gap) / 4;
        if (row_h >= 20) {
            for (0..4) |i| {
                const ry = body.y +| @as(u16, @intCast(i)) *| (row_h +| gap);
                lo.info_rows[i] = Rect.init(body.x, ry, body.w, row_h);
            }
        }
    }

    fn computeTextInputModal(lo: *Layout, w: u16, h: u16) void {
        if (w < 240 or h < 320) return;
        const mw: u16 = @min(@as(u16, 780), w -| 28);
        const mh: u16 = @min(@as(u16, 470), h -| 32);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const pad_x: u16 = if (lo.compact) 14 else 24;
        lo.input_card = Rect.init(mx, my, mw, mh);

        const inner = lo.input_card.insetXY(pad_x, 16);
        const s_title = inner.splitTop(34);
        lo.input_title = s_title.top;
        const s_gap1 = s_title.rest.splitTop(10).rest;
        const s_field = s_gap1.splitTop(if (lo.compact) 46 else 54);
        lo.input_field = s_field.top;

        const bot_h: u16 = if (lo.compact) 44 else 52;
        const s_bot = s_field.rest.splitBottom(bot_h);
        const btn_gap: u16 = if (lo.compact) 6 else 12;
        lo.input_clear_btn = s_bot.bottom.gridCell(4, 1, 0, 0, btn_gap, 0);
        lo.input_del_btn = s_bot.bottom.gridCell(4, 1, 1, 0, btn_gap, 0);
        lo.input_cancel_btn = s_bot.bottom.gridCell(4, 1, 2, 0, btn_gap, 0);
        lo.input_confirm_btn = s_bot.bottom.gridCell(4, 1, 3, 0, btn_gap, 0);

        const kbd_area = s_bot.rest.insetXY(0, 12);
        if (kbd_area.w >= 180 and kbd_area.h >= 120) {
            const kg_x: u16 = if (lo.compact) 4 else 8;
            const kg_y: u16 = if (lo.compact) 6 else 8;
            for (0..keypad_rows) |r_idx| {
                for (0..keypad_cols) |c_idx| {
                    lo.keypad_keys[r_idx][c_idx] = kbd_area.gridCell(
                        keypad_cols,
                        keypad_rows,
                        @intCast(c_idx),
                        @intCast(r_idx),
                        kg_x,
                        kg_y,
                    );
                }
            }
        }
    }

    fn computeMoveModal(lo: *Layout, w: u16, h: u16) void {
        if (w < 220 or h < 320) return;
        const mw: u16 = @min(@as(u16, 660), w -| 40);
        const mh: u16 = @min(@as(u16, 560), h -| 40);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const pad_x: u16 = if (lo.compact) 16 else 28;
        lo.move_card = Rect.init(mx, my, mw, mh);

        const inner = lo.move_card.insetXY(pad_x, 18);
        const s_title = inner.splitTop(34);
        lo.move_title = s_title.top;
        const s_sub = s_title.rest.splitTop(26);
        lo.move_subtitle = s_sub.top;

        const act_h: u16 = if (lo.compact) 46 else 54;
        const s_act = s_sub.rest.splitBottom(act_h);
        const act_gap: u16 = if (lo.compact) 12 else 20;
        lo.move_cancel_btn = s_act.bottom.gridCell(2, 1, 0, 0, act_gap, 0);
        lo.move_confirm_btn = s_act.bottom.gridCell(2, 1, 1, 0, act_gap, 0);

        const pager_h: u16 = if (lo.compact) 36 else 40;
        const s_pg = s_act.rest.splitBottom(pager_h + 10);
        const pg_row = s_pg.bottom.splitTop(pager_h).top;
        const pw: u16 = if (lo.compact) 84 else 112;
        lo.move_prev_btn = pg_row.splitLeft(pw).left;
        lo.move_next_btn = pg_row.splitRight(pw).right;
        if (lo.move_next_btn.x > lo.move_prev_btn.right() + 16) {
            lo.move_page_label = Rect.init(
                lo.move_prev_btn.right() +| 8,
                pg_row.y,
                lo.move_next_btn.x -| lo.move_prev_btn.right() -| 16,
                pg_row.h,
            );
        }

        const list_box = s_pg.rest.insetXY(0, 10);
        const row_h: u16 = if (lo.compact) 42 else 50;
        const gap: u16 = 8;
        if (list_box.h >= row_h) {
            const fit = @min(max_move_visible_rows, @as(usize, (list_box.h +| gap) / (row_h +| gap)));
            lo.move_visible_count = fit;
            for (0..fit) |i| {
                const ry = list_box.y +| @as(u16, @intCast(i)) *| (row_h +| gap);
                lo.move_rows[i] = Rect.init(list_box.x, ry, list_box.w, row_h);
            }
        }
    }

    fn computeDeleteModal(lo: *Layout, w: u16, h: u16) void {
        if (w < 200 or h < 200) return;
        const mw: u16 = @min(@as(u16, 620), w -| 40);
        const mh: u16 = @min(@as(u16, 268), h -| 40);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const pad_x: u16 = if (lo.compact) 18 else 32;
        lo.delete_card = Rect.init(mx, my, mw, mh);

        const inner = lo.delete_card.insetXY(pad_x, 22);
        const s_title = inner.splitTop(38);
        lo.delete_title = s_title.top;
        const s_target = s_title.rest.splitTop(44);
        lo.delete_target_rect = s_target.top;
        const s_warn = s_target.rest.splitTop(30);
        lo.delete_warn_rect = s_warn.top;

        const btn_h: u16 = if (lo.compact) 48 else 54;
        const bot = inner.splitBottom(btn_h).bottom;
        const gap: u16 = if (lo.compact) 14 else 24;
        lo.delete_cancel_btn = bot.gridCell(2, 1, 0, 0, gap, 0);
        lo.delete_confirm_btn = bot.gridCell(2, 1, 1, 0, gap, 0);
    }

    fn computeOptimizeModal(lo: *Layout, w: u16, h: u16) void {
        if (w < 220 or h < 300) return;
        const mw: u16 = @min(@as(u16, 720), w -| (if (lo.compact) @as(u16, 32) else 40));
        const mh: u16 = @min(if (lo.compact) @as(u16, 460) else 440, h -| 40);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const pad_x: u16 = if (lo.compact) 18 else 32;
        const pad_y: u16 = if (lo.compact) 20 else 24;
        lo.opt_card = Rect.init(mx, my, mw, mh);

        const inner = lo.opt_card.insetXY(pad_x, pad_y);
        const s_title = inner.splitTop(if (lo.compact) 36 else 42);
        lo.opt_title = s_title.top;
        const s_target = s_title.rest.splitTop(if (lo.compact) 30 else 34);
        lo.opt_target_rect = s_target.top;

        const btn_h: u16 = if (lo.compact) 48 else 54;
        const s_bot = s_target.rest.splitBottom(btn_h);
        const gap: u16 = if (lo.compact) 12 else 20;
        lo.opt_cancel_btn = s_bot.bottom.gridCell(2, 1, 0, 0, gap, 0);
        lo.opt_confirm_btn = s_bot.bottom.gridCell(2, 1, 1, 0, gap, 0);

        const mid = s_bot.rest.insetXY(0, 10);
        if (mid.h >= 80) {
            const warn_h: u16 = @min(mid.h * 60 / 100, if (lo.compact) @as(u16, 152) else 120);
            const s_warn = mid.splitTop(warn_h);
            lo.opt_warn_rect = s_warn.top;
            const s_safe = s_warn.rest.splitTop(8).rest;
            lo.opt_safe_rect = s_safe;
        }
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

test "files Layout.compute(1072, 1408) and (480, 800) have >=84px rows, zero overlaps, and zero OOB" {
    const viewports = [_]struct { w: u16, h: u16, theme: *const Theme }{
        .{ .w = 1072, .h = 1408, .theme = &Theme.epaper_light },
        .{ .w = 480, .h = 800, .theme = &Theme.epaper_light },
    };

    for (viewports) |vp| {
        const lo = Layout.compute(vp.w, vp.h, vp.theme);
        const root = lo.root;

        // Primary vertical zones are disjoint and inside root.
        try expectDisjointGroup(&.{ lo.header_bar, lo.breadcrumb_bar, lo.quick_jump_bar, lo.list_area, lo.footer_bar });
        for ([_]Rect{ lo.header_bar, lo.breadcrumb_bar, lo.quick_jump_bar, lo.list_area, lo.footer_bar }) |r| {
            try std.testing.expect(!r.isEmpty());
            try expectInside(root, r);
        }

        // Header controls disjoint and inside header_bar.
        try expectDisjointGroup(&.{ lo.header_back_pill, lo.header_title, lo.header_new_pill, lo.header_sort_pill });
        for ([_]Rect{ lo.header_back_pill, lo.header_title, lo.header_new_pill, lo.header_sort_pill }) |r| {
            try std.testing.expect(!r.isEmpty());
            try expectInside(lo.header_bar, r);
        }

        // Breadcrumb controls disjoint and inside breadcrumb_bar.
        try expectDisjointGroup(&.{ lo.breadcrumb_path, lo.breadcrumb_select_pill, lo.breadcrumb_up_pill });
        try expectInside(lo.breadcrumb_bar, lo.breadcrumb_path);
        try expectInside(lo.breadcrumb_bar, lo.breadcrumb_select_pill);
        try expectInside(lo.breadcrumb_bar, lo.breadcrumb_up_pill);
        try std.testing.expect(!lo.breadcrumb_select_pill.isEmpty());

        // Quick-jump chips disjoint and inside quick_jump_bar.
        try expectDisjointGroup(&lo.quick_jump_chips);
        for (lo.quick_jump_chips) |c| {
            try std.testing.expect(!c.isEmpty());
            try expectInside(lo.quick_jump_bar, c);
        }

        // List rows: >= 84 px tall, disjoint cards, disjoint body/action_btn.
        try std.testing.expect(lo.visible_row_count >= 5);
        var cards: [max_visible_rows]Rect = @splat(.{});
        for (0..lo.visible_row_count) |i| {
            const r = lo.rows[i];
            cards[i] = r.card;
            try std.testing.expect(r.card.h >= min_list_row_h);
            try expectInside(lo.list_area, r.card);
            try expectDisjointGroup(&.{ r.tap_body, r.action_btn });
            try expectInside(r.card, r.tap_body);
            try expectInside(r.card, r.action_btn);
            try expectDisjointGroup(&.{ r.icon_rect, r.name_rect, r.size_rect, r.action_btn });
            try expectDisjointGroup(&.{ r.checkbox_rect, r.bulk_icon_rect, r.bulk_name_rect, r.bulk_size_rect });
            try expectInside(r.card, r.checkbox_rect);
            try expectInside(r.card, r.bulk_icon_rect);
            try expectInside(r.card, r.bulk_name_rect);
        }
        try expectDisjointGroup(cards[0..lo.visible_row_count]);

        // Footer pagination controls & Bulk Action Bar (>= 44px tall, zero overlap).
        try expectDisjointGroup(&.{ lo.footer_prev_pill, lo.footer_page_label, lo.footer_next_pill });
        const bulk_btns = [_]Rect{ lo.bulk_all_btn, lo.bulk_move_btn, lo.bulk_opt_btn, lo.bulk_delete_btn, lo.bulk_done_btn };
        try expectDisjointGroup(&bulk_btns);
        for (bulk_btns) |b| {
            try std.testing.expect(!b.isEmpty());
            try std.testing.expect(b.h >= 44);
            try expectInside(lo.footer_bar, b);
        }

        // Action sheet modal buttons (6-btn standard + 7-btn optimizable book sheet).
        try expectInside(root, lo.sheet_card);
        try expectDisjointGroup(&lo.sheet_btns);
        for (lo.sheet_btns) |b| try expectInside(lo.sheet_card, b);

        try expectInside(root, lo.sheet_opt_card);
        try expectDisjointGroup(&lo.sheet_opt_btns);
        for (lo.sheet_opt_btns) |b| {
            try std.testing.expect(!b.isEmpty());
            try expectInside(lo.sheet_opt_card, b);
        }

        // Info modal.
        try expectInside(root, lo.info_card);
        try expectDisjointGroup(&.{ lo.info_title, lo.info_rows[0], lo.info_rows[1], lo.info_rows[2], lo.info_rows[3], lo.info_close_btn });
        for (lo.info_rows) |ir| try expectInside(lo.info_card, ir);
        try expectInside(lo.info_card, lo.info_close_btn);

        // Text input modal & keypad.
        try expectInside(root, lo.input_card);
        try expectDisjointGroup(&.{ lo.input_clear_btn, lo.input_del_btn, lo.input_cancel_btn, lo.input_confirm_btn });
        for (0..keypad_rows) |ri| {
            try expectDisjointGroup(&lo.keypad_keys[ri]);
            for (0..keypad_cols) |ci| try expectInside(lo.input_card, lo.keypad_keys[ri][ci]);
        }

        // Move folder picker modal.
        try expectInside(root, lo.move_card);
        try std.testing.expect(lo.move_visible_count >= 4);
        try expectDisjointGroup(lo.move_rows[0..lo.move_visible_count]);
        try expectDisjointGroup(&.{ lo.move_cancel_btn, lo.move_confirm_btn });

        // Delete confirmation modal.
        try expectInside(root, lo.delete_card);
        try expectDisjointGroup(&.{ lo.delete_cancel_btn, lo.delete_confirm_btn });

        // Destructive Optimize (.RBOOK) confirmation modal.
        try expectInside(root, lo.opt_card);
        try expectDisjointGroup(&.{ lo.opt_title, lo.opt_target_rect, lo.opt_warn_rect, lo.opt_safe_rect, lo.opt_cancel_btn, lo.opt_confirm_btn });
        for ([_]Rect{ lo.opt_title, lo.opt_target_rect, lo.opt_warn_rect, lo.opt_safe_rect, lo.opt_cancel_btn, lo.opt_confirm_btn }) |r| {
            try std.testing.expect(!r.isEmpty());
            try expectInside(lo.opt_card, r);
        }
    }
}
