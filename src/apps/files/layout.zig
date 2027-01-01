//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Single-source-of-truth responsive geometry (`Layout.compute` / `Layout.computeForApp`)
//! shared by `src/apps/files/render.zig`, `src/apps/files/render_modals.zig`,
//! and `src/apps/files/interaction.zig`.
//! Guarantees >= 84 px generous list rows, crisp non-overlapping controls,
//! and clean scaling from `1072x1408` E-Paper down to `480x800` compact
//! and narrow fault-injection canvases.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const files_app = @import("app.zig");
const features = @import("features.zig");

pub const Rect = ui_gfx.Rect;
pub const Theme = ui_gfx.Theme;

pub const max_visible_rows: usize = 10;
pub const max_move_visible_rows: usize = 6;
pub const max_breadcrumb_segs: usize = 6;
pub const min_list_row_h: u16 = 84;

pub const BreadcrumbSegment = struct {
    rect: Rect = .{},
    path_end: usize = 1,
    label_start: usize = 0,
    label_end: usize = 0,
    is_root: bool = false,
    is_ellipsis: bool = false,

    pub fn targetPath(self: BreadcrumbSegment, full_path: []const u8) []const u8 {
        if (self.is_root or self.path_end <= 1) return "/";
        return full_path[0..@min(self.path_end, full_path.len)];
    }

    pub fn label(self: BreadcrumbSegment, full_path: []const u8) []const u8 {
        if (self.is_root) return "SD";
        if (self.is_ellipsis) return "...";
        return full_path[self.label_start..@min(self.label_end, full_path.len)];
    }
};

/// Computes clickable breadcrumb segments inside `area` for `path` (e.g. `/BOOKS/SCI-FI` ->
/// `SD` / `BOOKS` / `SCI-FI`). Used identically by both renderer and touch hit-tester.
pub fn computeBreadcrumbSegments(
    path: []const u8,
    area: Rect,
    font_id: ui_gfx.FontId,
    out: *[max_breadcrumb_segs]BreadcrumbSegment,
) usize {
    if (area.isEmpty() or area.w < 32) return 0;

    // Collect raw path components (skipping leading '/').
    var raw_starts: [16]usize = undefined;
    var raw_ends: [16]usize = undefined;
    var raw_count: usize = 0;
    var i: usize = if (path.len > 0 and path[0] == '/') 1 else 0;
    while (i < path.len and raw_count < raw_starts.len) {
        while (i < path.len and path[i] == '/') : (i += 1) {}
        if (i >= path.len) break;
        const s = i;
        while (i < path.len and path[i] != '/') : (i += 1) {}
        raw_starts[raw_count] = s;
        raw_ends[raw_count] = i;
        raw_count += 1;
    }

    const sep_w: u16 = ui_gfx.measureText(font_id, " / ") +| 2;
    const pad_x: u16 = 8;
    const seg_h: u16 = @min(area.h -| 6, 38);
    const seg_y: u16 = area.y +| (area.h -| seg_h) / 2;

    // Determine how many trailing raw segments fit alongside root "SD".
    const root_w: u16 = @min(ui_gfx.measureText(font_id, "SD") +| pad_x * 2, area.w);
    const ell_w: u16 = ui_gfx.measureText(font_id, "...") +| pad_x;

    var start_raw: usize = 0;
    var use_ellipsis = false;
    while (start_raw < raw_count) {
        var total_w: u16 = root_w;
        var segs: usize = 1;
        if (use_ellipsis) {
            total_w = total_w +| sep_w +| ell_w;
            segs += 1;
        }
        var k: usize = start_raw;
        while (k < raw_count) : (k += 1) {
            const lbl = path[raw_starts[k]..raw_ends[k]];
            const sw = ui_gfx.measureText(font_id, lbl) +| pad_x * 2;
            total_w = total_w +| sep_w +| sw;
            segs += 1;
        }
        if (total_w <= area.w and segs <= max_breadcrumb_segs) break;
        start_raw += 1;
        use_ellipsis = true;
    }
    if (start_raw >= raw_count and raw_count > 0) {
        // Always keep at least the leaf segment (clamped to remaining width).
        start_raw = raw_count - 1;
        use_ellipsis = raw_count > 1;
    }

    var count: usize = 0;
    var cx: u16 = area.x;
    out[count] = .{
        .rect = Rect.init(cx, seg_y, @min(root_w, area.right() -| cx), seg_h),
        .path_end = 1,
        .is_root = true,
    };
    cx = out[count].rect.right();
    count += 1;

    if (use_ellipsis and count < max_breadcrumb_segs and cx +| sep_w +| 20 < area.right()) {
        cx = cx +| sep_w;
        const w_eff = @min(ell_w, area.right() -| cx);
        out[count] = .{
            .rect = Rect.init(cx, seg_y, w_eff, seg_h),
            .is_ellipsis = true,
        };
        cx = out[count].rect.right();
        count += 1;
    }

    var k: usize = start_raw;
    while (k < raw_count and count < max_breadcrumb_segs) : (k += 1) {
        if (cx +| sep_w +| 16 >= area.right()) break;
        cx = cx +| sep_w;
        const lbl = path[raw_starts[k]..raw_ends[k]];
        const want_w = ui_gfx.measureText(font_id, lbl) +| pad_x * 2;
        const w_eff = @min(want_w, area.right() -| cx);
        out[count] = .{
            .rect = Rect.init(cx, seg_y, w_eff, seg_h),
            .path_end = raw_ends[k],
            .label_start = raw_starts[k],
            .label_end = raw_ends[k],
        };
        cx = out[count].rect.right();
        count += 1;
    }
    return count;
}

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

    // Top chrome: Header + Breadcrumb + Quick-jump chips + Filter/Search bar
    header_bar: Rect = .{},
    header_back_pill: Rect = .{},
    header_title: Rect = .{},
    header_search_pill: Rect = .{},
    header_new_pill: Rect = .{},
    header_sort_pill: Rect = .{},
    header_sort_dir_pill: Rect = .{},

    breadcrumb_bar: Rect = .{},
    breadcrumb_path: Rect = .{},
    breadcrumb_refresh_pill: Rect = .{},
    breadcrumb_select_pill: Rect = .{},
    breadcrumb_up_pill: Rect = .{},
    bulk_breadcrumb_path: Rect = .{},
    bulk_prev_btn: Rect = .{},
    bulk_page_label: Rect = .{},
    bulk_next_btn: Rect = .{},

    quick_jump_bar: Rect = .{},
    quick_jump_chips: [files_app.QuickJump.all.len]Rect = @splat(.{}),

    filter_bar: Rect = .{},
    filter_chips: [features.TypeFilter.all_filters.len]Rect = @splat(.{}),
    search_input_pill: Rect = .{},
    search_scope_pill: Rect = .{},
    search_clear_pill: Rect = .{},

    clipboard_bar: Rect = .{},
    clipboard_label: Rect = .{},
    clipboard_paste_btn: Rect = .{},
    clipboard_clear_btn: Rect = .{},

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
    bulk_copy_btn: Rect = .{},
    bulk_cut_btn: Rect = .{},
    bulk_move_btn: Rect = .{},
    bulk_opt_btn: Rect = .{},
    bulk_delete_btn: Rect = .{},
    bulk_done_btn: Rect = .{},

    toast_rect: Rect = .{},

    // Action Sheet modal (standard 6-btn + Copy/Cut row):
    // [0]=Open, [1]=Rename, [2]=Move, [Copy|Cut], [4]=Info | divider | [3]=Delete | +12px | [5]=Cancel
    sheet_card: Rect = .{},
    sheet_title: Rect = .{},
    sheet_subtitle: Rect = .{},
    sheet_divider_y: u16 = 0,
    sheet_btns: [6]Rect = @splat(.{}),
    sheet_copy_btn: Rect = .{},
    sheet_cut_btn: Rect = .{},

    // Optimizable book Action Sheet modal (7-btn + Copy/Cut row):
    // [0]=Open, [1]=Rename, [2]=Move, [Copy|Cut], [4]=Info | divider | [6]=Convert (.RBOOK), [3]=Delete | +12px | [5]=Cancel
    sheet_opt_card: Rect = .{},
    sheet_opt_title: Rect = .{},
    sheet_opt_subtitle: Rect = .{},
    sheet_opt_divider_y: u16 = 0,
    sheet_opt_btns: [7]Rect = @splat(.{}),
    sheet_opt_copy_btn: Rect = .{},
    sheet_opt_cut_btn: Rect = .{},

    // Item Info modal (5 rows: Name, Path, Type, Size/Contents, Modified)
    info_card: Rect = .{},
    info_title: Rect = .{},
    info_rows: [5]Rect = @splat(.{}),
    info_close_btn: Rect = .{},

    // Shared VirtualKeyboard input modal (New Folder / Rename / Search)
    input_card: Rect = .{},
    input_title: Rect = .{},
    input_search_scope_btn: Rect = .{},
    kb_bounds: Rect = .{},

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

    // Delete Confirmation modal (with optional recursive folder delete checkbox)
    delete_card: Rect = .{},
    delete_title: Rect = .{},
    delete_target_rect: Rect = .{},
    delete_warn_rect: Rect = .{},
    delete_recursive_btn: Rect = .{},
    delete_cancel_btn: Rect = .{},
    delete_confirm_btn: Rect = .{},

    // Optimize (.RBOOK) Confirmation modal (with Keep Original toggle)
    opt_card: Rect = .{},
    opt_title: Rect = .{},
    opt_target_rect: Rect = .{},
    opt_warn_rect: Rect = .{},
    opt_safe_rect: Rect = .{},
    opt_keep_orig_btn: Rect = .{},
    opt_cancel_btn: Rect = .{},
    opt_confirm_btn: Rect = .{},

    pub fn compute(w: u16, h: u16, theme: *const Theme) Layout {
        return computeForApp(w, h, theme, false);
    }

    pub fn computeForApp(w: u16, h: u16, theme: *const Theme, clipboard_active: bool) Layout {
        var lo = Layout{
            .root = Rect.init(0, 0, w, h),
            .compact = w < 640,
        };
        if (w == 0 or h == 0) return lo;

        const pad: u16 = if (lo.compact) @min(@as(u16, 16), w / 16) else @min(theme.pad_screen, @max(w / 24, 12));
        const hdr_h: u16 = @min(h, if (lo.compact) @as(u16, 60) else 72);
        const bc_h: u16 = if (h >= 180) (if (lo.compact) @as(u16, 46) else 56) else 0;
        const qj_h: u16 = if (h >= 240) (if (lo.compact) @as(u16, 46) else 54) else 0;
        const flt_h: u16 = if (h >= 300) (if (lo.compact) @as(u16, 42) else 50) else 0;
        const foot_h: u16 = if (h >= 340) (if (lo.compact) @as(u16, 64) else 76) else 0;

        // 1. Primary vertical stack
        const s_hdr = lo.root.splitTop(hdr_h);
        lo.header_bar = s_hdr.top;
        const s_bc = s_hdr.rest.splitTop(bc_h);
        lo.breadcrumb_bar = s_bc.top;
        const s_qj = s_bc.rest.splitTop(qj_h);
        lo.quick_jump_bar = s_qj.top;
        const s_flt = s_qj.rest.splitTop(flt_h);
        lo.filter_bar = s_flt.top;
        const s_foot = s_flt.rest.splitBottom(foot_h);
        lo.footer_bar = s_foot.bottom;

        if (clipboard_active and s_foot.rest.h >= 180) {
            const clip_h: u16 = if (lo.compact) 46 else 52;
            const s_clip = s_foot.rest.splitTop(clip_h);
            lo.clipboard_bar = s_clip.top;
            lo.list_area = s_clip.rest;
        } else {
            lo.list_area = s_foot.rest;
        }

        // 2. Header bar controls: Home | Files | Search | New | Sort | ^/v
        if (lo.header_bar.h >= 44 and w >= 220) {
            const pill_h: u16 = if (lo.compact) 36 else 40;
            const pill_y: u16 = lo.header_bar.y +| (lo.header_bar.h -| pill_h) / 2;
            const gap: u16 = if (lo.compact) 6 else 10;

            const back_w: u16 = if (lo.compact) @min(@as(u16, 82), w / 5) else @min(@as(u16, 128), w / 6);
            const dir_w: u16 = if (lo.compact) 32 else 42;
            const sort_w: u16 = if (lo.compact) @min(@as(u16, 76), w / 5) else @min(@as(u16, 156), w / 5);
            const new_w: u16 = if (lo.compact) @min(@as(u16, 54), w / 7) else @min(@as(u16, 94), w / 8);
            const srch_w: u16 = if (lo.compact) @min(@as(u16, 66), w / 6) else @min(@as(u16, 114), w / 7);

            lo.header_back_pill = Rect.init(pad, pill_y, back_w, pill_h);
            lo.header_sort_dir_pill = Rect.init(w -| pad -| dir_w, pill_y, dir_w, pill_h);
            lo.header_sort_pill = Rect.init(lo.header_sort_dir_pill.x -| gap -| sort_w, pill_y, sort_w, pill_h);

            const new_x = lo.header_sort_pill.x -| gap -| new_w;
            if (new_x > lo.header_back_pill.right() +| gap) {
                lo.header_new_pill = Rect.init(new_x, pill_y, new_w, pill_h);
            }
            const right_anchor = if (!lo.header_new_pill.isEmpty()) lo.header_new_pill.x else lo.header_sort_pill.x;
            const srch_x = right_anchor -| gap -| srch_w;
            if (srch_x > lo.header_back_pill.right() +| gap +| 50) {
                lo.header_search_pill = Rect.init(srch_x, pill_y, srch_w, pill_h);
            }

            const title_l = lo.header_back_pill.right() +| (if (lo.compact) @as(u16, 8) else 14);
            const title_r = if (!lo.header_search_pill.isEmpty())
                lo.header_search_pill.x -| gap
            else if (!lo.header_new_pill.isEmpty())
                lo.header_new_pill.x -| gap
            else
                lo.header_sort_pill.x -| gap;
            if (title_r > title_l + 40) {
                lo.header_title = Rect.init(title_l, lo.header_bar.y, title_r - title_l, lo.header_bar.h);
            }
        }

        // 3. Breadcrumb bar:
        //    Normal mode: [clickable path] | [Refresh] [Up] [Select]
        //    Bulk mode:   [path] | [<] [p. X/Y] [>] [Done (same rect as Select)]
        if (!lo.breadcrumb_bar.isEmpty() and w >= 180) {
            const pill_h: u16 = if (lo.compact) 34 else 40;
            const pill_y: u16 = lo.breadcrumb_bar.y +| (lo.breadcrumb_bar.h -| pill_h) / 2;
            const gap: u16 = if (lo.compact) 6 else 10;
            const sel_w: u16 = if (lo.compact) 74 else 108;
            const up_w: u16 = if (lo.compact) 56 else 88;
            const ref_w: u16 = if (lo.compact) 58 else 104;

            lo.breadcrumb_select_pill = Rect.init(w -| pad -| sel_w, pill_y, sel_w, pill_h);
            const up_x = lo.breadcrumb_select_pill.x -| gap -| up_w;
            if (up_x > pad +| 48) {
                lo.breadcrumb_up_pill = Rect.init(up_x, pill_y, up_w, pill_h);
            }
            const ref_anchor = if (!lo.breadcrumb_up_pill.isEmpty()) lo.breadcrumb_up_pill.x else lo.breadcrumb_select_pill.x;
            const ref_x = ref_anchor -| gap -| ref_w;
            if (ref_x > pad +| 72) {
                lo.breadcrumb_refresh_pill = Rect.init(ref_x, pill_y, ref_w, pill_h);
            }
            const path_right = if (!lo.breadcrumb_refresh_pill.isEmpty())
                lo.breadcrumb_refresh_pill.x -| gap
            else if (!lo.breadcrumb_up_pill.isEmpty())
                lo.breadcrumb_up_pill.x -| gap
            else
                lo.breadcrumb_select_pill.x -| gap;
            if (path_right > pad +| 44) {
                lo.breadcrumb_path = Rect.init(pad, lo.breadcrumb_bar.y, path_right - pad, lo.breadcrumb_bar.h);
            }

            // Bulk-mode compact pagination controls inside breadcrumb bar (RA8FW-2599).
            const pg_btn_w: u16 = if (lo.compact) 38 else 48;
            const pg_lbl_w: u16 = if (lo.compact) 64 else 88;
            const pg_gap: u16 = if (lo.compact) 4 else 6;
            const next_x = lo.breadcrumb_select_pill.x -| gap -| pg_btn_w;
            const lbl_x = next_x -| pg_gap -| pg_lbl_w;
            const prev_x = lbl_x -| pg_gap -| pg_btn_w;
            if (prev_x > pad +| 40) {
                lo.bulk_next_btn = Rect.init(next_x, pill_y, pg_btn_w, pill_h);
                lo.bulk_page_label = Rect.init(lbl_x, pill_y, pg_lbl_w, pill_h);
                lo.bulk_prev_btn = Rect.init(prev_x, pill_y, pg_btn_w, pill_h);
                const bpath_r = lo.bulk_prev_btn.x -| gap;
                if (bpath_r > pad +| 36) {
                    lo.bulk_breadcrumb_path = Rect.init(pad, lo.breadcrumb_bar.y, bpath_r - pad, lo.breadcrumb_bar.h);
                }
            }
        }

        // 4. Quick-jump chips bar: Root, Books, Music, Photos, Apps
        if (!lo.quick_jump_bar.isEmpty() and w >= 220) {
            const chip_gap: u16 = if (lo.compact) 6 else 12;
            const chip_h: u16 = if (lo.compact) 34 else 38;
            const chip_y: u16 = lo.quick_jump_bar.y +| (lo.quick_jump_bar.h -| chip_h) / 2;
            const bar_inner = Rect.init(pad, chip_y, w -| pad * 2, chip_h);
            if (bar_inner.w >= 160) {
                for (0..files_app.QuickJump.all.len) |idx| {
                    lo.quick_jump_chips[idx] = bar_inner.gridCell(files_app.QuickJump.all.len, 1, @intCast(idx), 0, chip_gap, 0);
                }
            }
        }

        // 4b. Filter chips & Search bar (RA8FW-2643 / RA8FW-2646)
        if (!lo.filter_bar.isEmpty() and w >= 220) {
            const chip_gap: u16 = if (lo.compact) 4 else 10;
            const chip_h: u16 = if (lo.compact) 32 else 36;
            const chip_y: u16 = lo.filter_bar.y +| (lo.filter_bar.h -| chip_h) / 2;
            const bar_inner = Rect.init(pad, chip_y, w -| pad * 2, chip_h);
            if (bar_inner.w >= 160) {
                for (0..features.TypeFilter.all_filters.len) |idx| {
                    lo.filter_chips[idx] = bar_inner.gridCell(features.TypeFilter.all_filters.len, 1, @intCast(idx), 0, chip_gap, 0);
                }
                const clr_w: u16 = if (lo.compact) 64 else 92;
                const scp_w: u16 = if (lo.compact) 78 else 118;
                const s_gap: u16 = if (lo.compact) 6 else 10;
                lo.search_clear_pill = Rect.init(bar_inner.right() -| clr_w, chip_y, clr_w, chip_h);
                lo.search_scope_pill = Rect.init(lo.search_clear_pill.x -| s_gap -| scp_w, chip_y, scp_w, chip_h);
                const inp_r = lo.search_scope_pill.x -| s_gap;
                if (inp_r > bar_inner.x +| 60) {
                    lo.search_input_pill = Rect.init(bar_inner.x, chip_y, inp_r - bar_inner.x, chip_h);
                }
            }
        }

        // 4c. Persistent Clipboard Banner (RA8FW-2646)
        if (!lo.clipboard_bar.isEmpty() and w >= 220) {
            const btn_h: u16 = if (lo.compact) 34 else 38;
            const btn_y: u16 = lo.clipboard_bar.y +| (lo.clipboard_bar.h -| btn_h) / 2;
            const gap: u16 = if (lo.compact) 6 else 10;
            const clr_w: u16 = if (lo.compact) 64 else 90;
            const pst_w: u16 = if (lo.compact) 96 else 136;
            lo.clipboard_clear_btn = Rect.init(w -| pad -| clr_w, btn_y, clr_w, btn_h);
            lo.clipboard_paste_btn = Rect.init(lo.clipboard_clear_btn.x -| gap -| pst_w, btn_y, pst_w, btn_h);
            const lbl_r = lo.clipboard_paste_btn.x -| gap;
            if (lbl_r > pad +| 40) {
                lo.clipboard_label = Rect.init(pad, lo.clipboard_bar.y, lbl_r - pad, lo.clipboard_bar.h);
            }
        }

        // 5. File list rows (always >= 84 px tall when space permits)
        if (!lo.list_area.isEmpty() and w >= 160) {
            const pad_y: u16 = if (lo.compact) 8 else 14;
            const inner = lo.list_area.insetXY(pad, pad_y);
            const row_h: u16 = if (lo.compact) min_list_row_h else 94;
            const row_gap: u16 = if (lo.compact) 6 else 10;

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

        // 6. Bottom pagination + SD space meter bar (standard) & Bulk Action Bar (bulk_mode, >= 44px tall)
        if (!lo.footer_bar.isEmpty() and w >= 200) {
            const pill_h: u16 = if (lo.compact) 40 else 46;
            const pill_y: u16 = lo.footer_bar.y +| (lo.footer_bar.h -| pill_h) / 2;
            const btn_w: u16 = if (lo.compact) @min(@as(u16, 98), w / 4) else @min(@as(u16, 152), w / 4);
            lo.footer_prev_pill = Rect.init(pad, pill_y, btn_w, pill_h);
            lo.footer_next_pill = Rect.init(w -| pad -| btn_w, pill_y, btn_w, pill_h);
            const lbl_l = lo.footer_prev_pill.right() +| 8;
            const lbl_r = lo.footer_next_pill.x -| 8;
            if (lbl_r > lbl_l + 40) {
                lo.footer_page_label = Rect.init(lbl_l, lo.footer_bar.y, lbl_r - lbl_l, lo.footer_bar.h);
            }

            const bulk_h: u16 = @min(lo.footer_bar.h -| 4, if (lo.compact) @as(u16, 44) else 48);
            const bulk_y: u16 = lo.footer_bar.y +| (lo.footer_bar.h -| bulk_h) / 2;
            const bulk_gap: u16 = if (lo.compact) 4 else 10;
            const inner_w: u16 = w -| pad * 2;
            if (inner_w >= bulk_gap * 6 + 140) {
                const avail: u16 = inner_w -| bulk_gap * 6;
                const w_all: u16 = avail * 12 / 100;
                const w_copy: u16 = avail * 14 / 100;
                const w_cut: u16 = avail * 12 / 100;
                const w_move: u16 = avail * 15 / 100;
                const w_opt: u16 = avail * 17 / 100;
                const w_del: u16 = avail * 15 / 100;
                const w_done: u16 = avail -| w_all -| w_copy -| w_cut -| w_move -| w_opt -| w_del;
                var bx: u16 = pad;
                lo.bulk_all_btn = Rect.init(bx, bulk_y, w_all, bulk_h);
                bx = lo.bulk_all_btn.right() +| bulk_gap;
                lo.bulk_copy_btn = Rect.init(bx, bulk_y, w_copy, bulk_h);
                bx = lo.bulk_copy_btn.right() +| bulk_gap;
                lo.bulk_cut_btn = Rect.init(bx, bulk_y, w_cut, bulk_h);
                bx = lo.bulk_cut_btn.right() +| bulk_gap;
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

        // Bulk-mode sub-rects: crisp left checkbox + icon + name/meta + optional right size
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
        const btn_h: u16 = if (lo.compact) 44 else 54;
        const gap: u16 = if (lo.compact) 8 else 10;
        const div_extra: u16 = if (lo.compact) 12 else 18;
        const cancel_extra: u16 = 12;
        const pad_x: u16 = if (lo.compact) 18 else 28;
        const hdr_h: u16 = if (lo.compact) 68 else 80;
        const slots: u16 = 7; // Open, Rename, Move, [Copy|Cut], Info, Delete, Cancel
        const mh: u16 = @min(hdr_h +| slots * btn_h +| (slots - 1) * gap +| div_extra +| cancel_extra +| 28, h -| 32);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        lo.sheet_card = Rect.init(mx, my, mw, mh);
        lo.sheet_title = Rect.init(mx +| pad_x, my +| 14, mw -| pad_x * 2, 32);
        lo.sheet_subtitle = Rect.init(mx +| pad_x, my +| 46, mw -| pad_x * 2, 24);

        const list_top = my +| hdr_h;
        const avail_h = (my +| mh) -| list_top -| 16;
        const total_gaps = (slots - 1) * gap +| div_extra +| cancel_extra;
        const eff_btn_h: u16 = @min(btn_h, (avail_h -| total_gaps) / slots);
        if (eff_btn_h >= 24) {
            const full_w = mw -| pad_x * 2;
            var cur_y: u16 = list_top;
            const before_clip = [_]usize{ 0, 1, 2 };
            for (before_clip) |btn_idx| {
                lo.sheet_btns[btn_idx] = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
                cur_y = cur_y +| eff_btn_h +| gap;
            }
            const clip_row = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
            lo.sheet_copy_btn = clip_row.gridCell(2, 1, 0, 0, gap, 0);
            lo.sheet_cut_btn = clip_row.gridCell(2, 1, 1, 0, gap, 0);
            cur_y = cur_y +| eff_btn_h +| gap;

            lo.sheet_btns[4] = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
            cur_y = cur_y +| eff_btn_h +| gap;

            lo.sheet_divider_y = cur_y +| (div_extra / 2);
            cur_y = cur_y +| div_extra;

            lo.sheet_btns[3] = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
            cur_y = cur_y +| eff_btn_h +| gap +| cancel_extra;

            lo.sheet_btns[5] = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
        }
    }

    fn computeOptimizeActionSheet(lo: *Layout, w: u16, h: u16) void {
        if (w < 200 or h < 320) return;
        const mw: u16 = @min(@as(u16, 620), w -| 40);
        const btn_h: u16 = if (lo.compact) 42 else 52;
        const gap: u16 = if (lo.compact) 7 else 9;
        const div_extra: u16 = if (lo.compact) 12 else 18;
        const cancel_extra: u16 = 12;
        const pad_x: u16 = if (lo.compact) 18 else 28;
        const hdr_h: u16 = if (lo.compact) 68 else 80;
        const slots: u16 = 8; // Open, Rename, Move, [Copy|Cut], Info | divider | Convert (.RBOOK), Delete | Cancel
        const mh: u16 = @min(hdr_h +| slots * btn_h +| (slots - 1) * gap +| div_extra +| cancel_extra +| 28, h -| 32);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        lo.sheet_opt_card = Rect.init(mx, my, mw, mh);
        lo.sheet_opt_title = Rect.init(mx +| pad_x, my +| 14, mw -| pad_x * 2, 32);
        lo.sheet_opt_subtitle = Rect.init(mx +| pad_x, my +| 46, mw -| pad_x * 2, 24);

        const list_top = my +| hdr_h;
        const avail_h = (my +| mh) -| list_top -| 16;
        const total_gaps = (slots - 1) * gap +| div_extra +| cancel_extra;
        const eff_btn_h: u16 = @min(btn_h, (avail_h -| total_gaps) / slots);
        if (eff_btn_h >= 24) {
            const full_w = mw -| pad_x * 2;
            var cur_y: u16 = list_top;
            for ([_]usize{ 0, 1, 2 }) |btn_idx| {
                lo.sheet_opt_btns[btn_idx] = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
                cur_y = cur_y +| eff_btn_h +| gap;
            }
            const clip_row = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
            lo.sheet_opt_copy_btn = clip_row.gridCell(2, 1, 0, 0, gap, 0);
            lo.sheet_opt_cut_btn = clip_row.gridCell(2, 1, 1, 0, gap, 0);
            cur_y = cur_y +| eff_btn_h +| gap;

            lo.sheet_opt_btns[4] = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
            cur_y = cur_y +| eff_btn_h +| gap;

            // RA8FW-2601: Destructive Convert (.RBOOK) [6] placed BELOW divider alongside Delete [3].
            lo.sheet_opt_divider_y = cur_y +| (div_extra / 2);
            cur_y = cur_y +| div_extra;

            lo.sheet_opt_btns[6] = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
            cur_y = cur_y +| eff_btn_h +| gap;

            lo.sheet_opt_btns[3] = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
            cur_y = cur_y +| eff_btn_h +| gap +| cancel_extra;

            lo.sheet_opt_btns[5] = Rect.init(mx +| pad_x, cur_y, full_w, eff_btn_h);
        }
    }

    fn computeInfoModal(lo: *Layout, w: u16, h: u16) void {
        if (w < 200 or h < 260) return;
        const mw: u16 = @min(@as(u16, 640), w -| 40);
        const mh: u16 = @min(if (lo.compact) @as(u16, 336) else 388, h -| 36);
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
        const row_h: u16 = (body.h -| 4 * gap) / 5;
        if (row_h >= 20) {
            for (0..5) |i| {
                const ry = body.y +| @as(u16, @intCast(i)) *| (row_h +| gap);
                lo.info_rows[i] = Rect.init(body.x, ry, body.w, row_h);
            }
        }
    }

    fn computeTextInputModal(lo: *Layout, w: u16, h: u16) void {
        if (w < 260 or h < 300) return;
        lo.kb_bounds = ui_gfx.keyboard.KeyboardState.defaultBoundsFor(w, h);
        const banner_h: u16 = if (lo.compact) 46 else 56;
        const banner_y: u16 = lo.kb_bounds.y -| banner_h;
        lo.input_card = Rect.init(0, banner_y, w, h -| banner_y);

        const pad_x: u16 = if (lo.compact) 14 else 24;
        const scope_w: u16 = if (lo.compact) 96 else 136;
        const scope_h: u16 = if (lo.compact) 34 else 38;
        lo.input_search_scope_btn = Rect.init(
            w -| pad_x -| scope_w,
            banner_y +| (banner_h -| scope_h) / 2,
            scope_w,
            scope_h,
        );
        const title_r = lo.input_search_scope_btn.x -| 10;
        if (title_r > pad_x +| 60) {
            lo.input_title = Rect.init(pad_x, banner_y, title_r - pad_x, banner_h);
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
        if (w < 200 or h < 220) return;
        const mw: u16 = @min(@as(u16, 620), w -| 40);
        const mh: u16 = @min(@as(u16, 326), h -| 40);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const pad_x: u16 = if (lo.compact) 18 else 32;
        lo.delete_card = Rect.init(mx, my, mw, mh);

        const inner = lo.delete_card.insetXY(pad_x, 20);
        const s_title = inner.splitTop(38);
        lo.delete_title = s_title.top;
        const s_target = s_title.rest.splitTop(40);
        lo.delete_target_rect = s_target.top;
        const s_warn = s_target.rest.splitTop(28);
        lo.delete_warn_rect = s_warn.top;

        const btn_h: u16 = if (lo.compact) 48 else 54;
        const s_bot = s_warn.rest.splitBottom(btn_h);
        const gap: u16 = if (lo.compact) 14 else 24;
        lo.delete_cancel_btn = s_bot.bottom.gridCell(2, 1, 0, 0, gap, 0);
        lo.delete_confirm_btn = s_bot.bottom.gridCell(2, 1, 1, 0, gap, 0);

        const rec_h: u16 = @min(if (lo.compact) @as(u16, 40) else 44, s_bot.rest.h -| 10);
        if (rec_h >= 28) {
            lo.delete_recursive_btn = Rect.init(
                s_bot.rest.x,
                s_bot.rest.y +| (s_bot.rest.h -| rec_h) / 2,
                s_bot.rest.w,
                rec_h,
            );
        }
    }

    fn computeOptimizeModal(lo: *Layout, w: u16, h: u16) void {
        if (w < 220 or h < 320) return;
        const mw: u16 = @min(@as(u16, 720), w -| (if (lo.compact) @as(u16, 32) else 40));
        const mh: u16 = @min(if (lo.compact) @as(u16, 510) else 500, h -| 36);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const pad_x: u16 = if (lo.compact) 18 else 32;
        const pad_y: u16 = if (lo.compact) 18 else 22;
        lo.opt_card = Rect.init(mx, my, mw, mh);

        const inner = lo.opt_card.insetXY(pad_x, pad_y);
        const s_title = inner.splitTop(if (lo.compact) 36 else 42);
        lo.opt_title = s_title.top;
        const s_target = s_title.rest.splitTop(if (lo.compact) 28 else 32);
        lo.opt_target_rect = s_target.top;

        const btn_h: u16 = if (lo.compact) 48 else 54;
        const s_bot = s_target.rest.splitBottom(btn_h);
        const gap: u16 = if (lo.compact) 12 else 20;
        lo.opt_cancel_btn = s_bot.bottom.gridCell(2, 1, 0, 0, gap, 0);
        lo.opt_confirm_btn = s_bot.bottom.gridCell(2, 1, 1, 0, gap, 0);

        const keep_h: u16 = if (lo.compact) 42 else 46;
        const s_keep = s_bot.rest.splitBottom(keep_h + 10);
        lo.opt_keep_orig_btn = Rect.init(s_keep.bottom.x, s_keep.bottom.y, s_keep.bottom.w, keep_h);

        const mid = s_keep.rest.insetXY(0, 8);
        if (mid.h >= 68) {
            const warn_h: u16 = @min(mid.h * 60 / 100, if (lo.compact) @as(u16, 140) else 116);
            const s_warn = mid.splitTop(warn_h);
            lo.opt_warn_rect = s_warn.top;
            const s_safe = s_warn.rest.splitTop(6).rest;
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
        for ([_]bool{ false, true }) |clip_active| {
            const lo = Layout.computeForApp(vp.w, vp.h, vp.theme, clip_active);
            const root = lo.root;

            // Primary vertical zones are disjoint and inside root.
            try expectDisjointGroup(&.{
                lo.header_bar,
                lo.breadcrumb_bar,
                lo.quick_jump_bar,
                lo.filter_bar,
                lo.clipboard_bar,
                lo.list_area,
                lo.footer_bar,
            });
            for ([_]Rect{ lo.header_bar, lo.breadcrumb_bar, lo.quick_jump_bar, lo.filter_bar, lo.list_area, lo.footer_bar }) |r| {
                try std.testing.expect(!r.isEmpty());
                try expectInside(root, r);
            }
            if (clip_active) {
                try std.testing.expect(!lo.clipboard_bar.isEmpty());
                try expectDisjointGroup(&.{ lo.clipboard_label, lo.clipboard_paste_btn, lo.clipboard_clear_btn });
                try expectInside(lo.clipboard_bar, lo.clipboard_paste_btn);
                try expectInside(lo.clipboard_bar, lo.clipboard_clear_btn);
            }

            // Header controls disjoint and inside header_bar.
            const hdr_ctrls = [_]Rect{
                lo.header_back_pill,
                lo.header_title,
                lo.header_search_pill,
                lo.header_new_pill,
                lo.header_sort_pill,
                lo.header_sort_dir_pill,
            };
            try expectDisjointGroup(&hdr_ctrls);
            for (hdr_ctrls) |r| {
                try std.testing.expect(!r.isEmpty());
                try expectInside(lo.header_bar, r);
            }

            // Breadcrumb controls (normal + bulk pagination) disjoint and inside breadcrumb_bar.
            try expectDisjointGroup(&.{ lo.breadcrumb_path, lo.breadcrumb_refresh_pill, lo.breadcrumb_up_pill, lo.breadcrumb_select_pill });
            try expectDisjointGroup(&.{ lo.bulk_breadcrumb_path, lo.bulk_prev_btn, lo.bulk_page_label, lo.bulk_next_btn, lo.breadcrumb_select_pill });
            for ([_]Rect{ lo.breadcrumb_path, lo.breadcrumb_refresh_pill, lo.breadcrumb_up_pill, lo.breadcrumb_select_pill, lo.bulk_prev_btn, lo.bulk_page_label, lo.bulk_next_btn }) |r| {
                try std.testing.expect(!r.isEmpty());
                try expectInside(lo.breadcrumb_bar, r);
            }

            // Quick-jump and filter chips disjoint.
            try expectDisjointGroup(&lo.quick_jump_chips);
            try expectDisjointGroup(&lo.filter_chips);
            try expectDisjointGroup(&.{ lo.search_input_pill, lo.search_scope_pill, lo.search_clear_pill });

            // List rows: >= 84 px tall, >= 5 rows even with clipboard banner active.
            try std.testing.expect(lo.visible_row_count >= 5);
            var cards: [max_visible_rows]Rect = @splat(.{});
            for (0..lo.visible_row_count) |i| {
                const r = lo.rows[i];
                cards[i] = r.card;
                try std.testing.expect(r.card.h >= min_list_row_h);
                try expectInside(lo.list_area, r.card);
                try expectDisjointGroup(&.{ r.tap_body, r.action_btn });
                try expectDisjointGroup(&.{ r.icon_rect, r.name_rect, r.size_rect, r.action_btn });
                try expectDisjointGroup(&.{ r.checkbox_rect, r.bulk_icon_rect, r.bulk_name_rect, r.bulk_size_rect });
            }
            try expectDisjointGroup(cards[0..lo.visible_row_count]);

            // Footer pagination controls & 7-button Bulk Action Bar (>= 44px tall, zero overlap).
            try expectDisjointGroup(&.{ lo.footer_prev_pill, lo.footer_page_label, lo.footer_next_pill });
            const bulk_btns = [_]Rect{
                lo.bulk_all_btn,
                lo.bulk_copy_btn,
                lo.bulk_cut_btn,
                lo.bulk_move_btn,
                lo.bulk_opt_btn,
                lo.bulk_delete_btn,
                lo.bulk_done_btn,
            };
            try expectDisjointGroup(&bulk_btns);
            for (bulk_btns) |b| {
                try std.testing.expect(!b.isEmpty());
                try std.testing.expect(b.h >= 44);
                try expectInside(lo.footer_bar, b);
            }

            // Action sheet modals: Copy/Cut split row + Convert (.RBOOK) strictly below divider.
            try expectInside(root, lo.sheet_card);
            try expectDisjointGroup(&.{ lo.sheet_btns[0], lo.sheet_btns[1], lo.sheet_btns[2], lo.sheet_copy_btn, lo.sheet_cut_btn, lo.sheet_btns[4], lo.sheet_btns[3], lo.sheet_btns[5] });

            try expectInside(root, lo.sheet_opt_card);
            try expectDisjointGroup(&.{ lo.sheet_opt_btns[0], lo.sheet_opt_btns[1], lo.sheet_opt_btns[2], lo.sheet_opt_copy_btn, lo.sheet_opt_cut_btn, lo.sheet_opt_btns[4], lo.sheet_opt_btns[6], lo.sheet_opt_btns[3], lo.sheet_opt_btns[5] });
            try std.testing.expect(lo.sheet_opt_btns[6].y > lo.sheet_opt_divider_y);
            try std.testing.expect(lo.sheet_opt_btns[3].y > lo.sheet_opt_btns[6].y);

            // Info modal (5 rows).
            try expectInside(root, lo.info_card);
            try expectDisjointGroup(&.{ lo.info_title, lo.info_rows[0], lo.info_rows[1], lo.info_rows[2], lo.info_rows[3], lo.info_rows[4], lo.info_close_btn });

            // VirtualKeyboard input modal.
            try expectInside(root, lo.input_card);
            try expectInside(lo.input_card, lo.kb_bounds);
            try expectDisjointGroup(&.{ lo.input_title, lo.input_search_scope_btn, lo.kb_bounds });

            // Delete confirmation modal (with recursive toggle).
            try expectInside(root, lo.delete_card);
            try expectDisjointGroup(&.{ lo.delete_title, lo.delete_target_rect, lo.delete_warn_rect, lo.delete_recursive_btn, lo.delete_cancel_btn, lo.delete_confirm_btn });

            // Optimize confirmation modal (with Keep Original toggle).
            try expectInside(root, lo.opt_card);
            try expectDisjointGroup(&.{ lo.opt_title, lo.opt_target_rect, lo.opt_warn_rect, lo.opt_safe_rect, lo.opt_keep_orig_btn, lo.opt_cancel_btn, lo.opt_confirm_btn });
        }
    }
}

test "computeBreadcrumbSegments builds clickable segments and elides deep paths cleanly" {
    const lo = Layout.compute(1072, 1408, &Theme.epaper_light);
    var segs: [max_breadcrumb_segs]BreadcrumbSegment = undefined;
    const n1 = computeBreadcrumbSegments("/BOOKS/SCI-FI", lo.breadcrumb_path, ui_gfx.Theme.epaper_light.font(.body), &segs);
    try std.testing.expectEqual(@as(usize, 3), n1);
    try std.testing.expectEqualStrings("SD", segs[0].label("/BOOKS/SCI-FI"));
    try std.testing.expectEqualStrings("/", segs[0].targetPath("/BOOKS/SCI-FI"));
    try std.testing.expectEqualStrings("BOOKS", segs[1].label("/BOOKS/SCI-FI"));
    try std.testing.expectEqualStrings("/BOOKS", segs[1].targetPath("/BOOKS/SCI-FI"));
    try std.testing.expectEqualStrings("SCI-FI", segs[2].label("/BOOKS/SCI-FI"));
    try std.testing.expectEqualStrings("/BOOKS/SCI-FI", segs[2].targetPath("/BOOKS/SCI-FI"));
    try expectDisjointGroup(&.{ segs[0].rect, segs[1].rect, segs[2].rect });
}
