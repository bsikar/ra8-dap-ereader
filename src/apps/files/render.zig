//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Editorial E-Ink renderer for the first-party File Explorer app (`files`).
//! Built strictly on `ui_gfx` (`Surface`, `Color`, `Rect`, `Theme`, `RenderCtx`,
//! baked 4-bit AA fonts, vector primitives & icons) with single-source geometry
//! from `src/apps/files/layout.zig` and zero heap allocation.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const files_app = @import("app.zig");
const files_layout = @import("layout.zig");

pub const Surface = ui_gfx.Surface;
pub const Color = ui_gfx.Color;
pub const Rect = ui_gfx.Rect;
pub const Theme = ui_gfx.Theme;
pub const RenderCtx = ui_gfx.RenderCtx;
pub const Layout = files_layout.Layout;

pub const RenderStats = struct {
    rows_drawn: usize = 0,
    modal_drawn: files_app.ModalState = .none,
    empty_state_drawn: bool = false,
    toast_drawn: bool = false,
};

pub const Renderer = struct {
    pub const draw = renderDraw;
};

pub const draw = renderDraw;

/// Local middle/end ellipsis helper guaranteeing pixel width `<= max_w`
/// without overflowing narrow rows (swappable with `ui_gfx/fmt.zig`).
pub fn formatEllipsis(font_id: ui_gfx.FontId, text: []const u8, max_w: u16, out: []u8) []const u8 {
    if (text.len == 0 or max_w == 0) return "";
    if (ui_gfx.measureText(font_id, text) <= max_w) return text;

    const ell = "...";
    const ell_w = ui_gfx.measureText(font_id, ell);
    if (max_w <= ell_w or out.len < ell.len) return ell[0..@min(ell.len, out.len)];

    // Preserve file extension (or short tail) via middle ellipsis when space allows.
    const dot_opt = std.mem.lastIndexOfScalar(u8, text, '.');
    var suffix_start: usize = text.len;
    if (dot_opt) |dot| {
        const ext_len = text.len - dot;
        if (dot > 1 and ext_len >= 2 and ext_len <= 8) {
            suffix_start = dot;
        }
    }
    if (suffix_start == text.len and text.len >= 10) {
        suffix_start = text.len - 4;
    }

    const suffix = text[suffix_start..];
    const suffix_w = ui_gfx.measureText(font_id, suffix);
    if (suffix.len > 0 and ell_w +| suffix_w +| 24 <= max_w and suffix.len + ell.len + 1 <= out.len) {
        const avail_prefix_w = max_w -| ell_w -| suffix_w;
        const max_prefix_bytes = @min(suffix_start, out.len - ell.len - suffix.len);
        var p_len: usize = 0;
        while (p_len < max_prefix_bytes) {
            const next_len = p_len + 1;
            if (ui_gfx.measureText(font_id, text[0..next_len]) > avail_prefix_w) break;
            p_len = next_len;
        }
        if (p_len >= 2) {
            @memcpy(out[0..p_len], text[0..p_len]);
            @memcpy(out[p_len..][0..ell.len], ell);
            @memcpy(out[p_len + ell.len ..][0..suffix.len], suffix);
            return out[0 .. p_len + ell.len + suffix.len];
        }
    }

    // Fallback: clean end ellipsis within `max_w`.
    const avail_w = max_w -| ell_w;
    const max_bytes = @min(text.len, out.len - ell.len);
    var end_len: usize = 0;
    while (end_len < max_bytes) {
        const next_len = end_len + 1;
        if (ui_gfx.measureText(font_id, text[0..next_len]) > avail_w) break;
        end_len = next_len;
    }
    @memcpy(out[0..end_len], text[0..end_len]);
    @memcpy(out[end_len..][0..ell.len], ell);
    return out[0 .. end_len + ell.len];
}

fn txt(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, s: []const u8, al: ui_gfx.TextAlign, fg: Color, bg: Color) void {
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(role), r, s, al, fg, bg);
}

fn drawPillBtn(
    ctx: RenderCtx,
    r: Rect,
    role: ui_gfx.FontRole,
    label: []const u8,
    filled: bool,
    enabled: bool,
    bg_surface: Color,
) void {
    if (r.w < 12 or r.h < 12) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    if (!enabled) {
        ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.surface);
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, th.border);
        txt(ctx, r.insetXY(6, 0), role, label, .center, th.muted, th.surface);
        return;
    }
    const fill_c = if (filled) th.accent else bg_surface;
    const fg_c = if (filled) th.accent_fg else th.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
    txt(ctx, r.insetXY(6, 0), role, label, .center, fg_c, fill_c);
}

fn drawEntryIcon(ctx: RenderCtx, kind: files_app.EntryKind, r: Rect, fg: Color, bg: Color) void {
    if (r.w < 16 or r.h < 16) return;
    const s = @min(r.w, r.h);
    const x = r.x +| (r.w -| s) / 2;
    const y = r.y +| (r.h -| s) / 2;
    const t: u16 = if (s >= 32) 2 else 1;
    switch (kind) {
        .dir => {
            const tab_w: u16 = s * 5 / 12;
            const tab_h: u16 = @max(s / 6, 4);
            const bx: u16 = x +| s / 10;
            const by: u16 = y +| s / 6;
            const bw: u16 = s -| s / 5;
            const bh: u16 = s * 2 / 3;
            ui_gfx.fillRoundedRect(ctx.surf, Rect.init(bx, by, tab_w, tab_h +| 3), 2, fg);
            ui_gfx.fillRoundedRect(ctx.surf, Rect.init(bx, by +| tab_h, bw, bh -| tab_h), 4, bg);
            ui_gfx.strokeRoundedRect(ctx.surf, Rect.init(bx, by +| tab_h, bw, bh -| tab_h), 4, t, fg);
            ctx.surf.hline(bx +| 4, by +| tab_h +| 5, bw -| 8, fg);
        },
        .book => ui_gfx.drawIcon(ctx.surf, .book, x, y, s, fg, bg),
        .audio => ui_gfx.drawIcon(ctx.surf, .music, x, y, s, fg, bg),
        .image => ui_gfx.drawIcon(ctx.surf, .camera, x, y, s, fg, bg),
        .app_pkg => {
            const bx: u16 = x +| s / 8;
            const by: u16 = y +| s / 8;
            const bs: u16 = s * 3 / 4;
            ui_gfx.strokeRoundedRect(ctx.surf, Rect.init(bx, by, bs, bs), 5, t, fg);
            ctx.surf.hline(bx +| 2, by +| bs / 3, bs -| 4, fg);
            ctx.surf.vline(bx +| bs / 2, by +| 2, bs -| 4, fg);
            ui_gfx.fillRoundedRect(ctx.surf, Rect.init(bx +| bs * 3 / 8, by +| bs / 3 -| 3, bs / 4, 6), 2, fg);
        },
        .other => {
            const bx: u16 = x +| s / 5;
            const by: u16 = y +| s / 10;
            const bw: u16 = s * 3 / 5;
            const bh: u16 = s * 4 / 5;
            ui_gfx.strokeRoundedRect(ctx.surf, Rect.init(bx, by, bw, bh), 3, t, fg);
            const lx = bx +| 5;
            const lw = bw -| 10;
            if (lw >= 6) {
                ctx.surf.hline(lx, by +| bh * 3 / 10, lw, fg);
                ctx.surf.hline(lx, by +| bh * 5 / 10, lw, fg);
                ctx.surf.hline(lx, by +| bh * 7 / 10, lw * 2 / 3, fg);
            }
        },
    }
}

fn renderDraw(app: *const files_app.FilesApp, ctx: RenderCtx) RenderStats {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    var stats = RenderStats{};
    ctx.surf.clear(ctx.theme.bg);
    if (w == 0 or h == 0) return stats;

    const lo = Layout.compute(w, h, ctx.theme);
    drawHeader(app, ctx, &lo);
    drawBreadcrumb(app, ctx, &lo);
    drawQuickJumps(app, ctx, &lo);

    if (!app.sd_mounted or app.entry_count == 0) {
        drawEmptyState(app, ctx, &lo);
        stats.empty_state_drawn = true;
    } else {
        stats.rows_drawn = drawFileList(app, ctx, &lo);
    }

    drawFooter(app, ctx, &lo);

    if (app.toast != .none and app.modal == .none) {
        drawToast(app, ctx, &lo);
        stats.toast_drawn = true;
    }

    switch (app.modal) {
        .none => {},
        .action_sheet => {
            drawActionSheet(app, ctx, &lo);
            stats.modal_drawn = .action_sheet;
        },
        .info_sheet => {
            drawInfoModal(app, ctx, &lo);
            stats.modal_drawn = .info_sheet;
        },
        .text_input => {
            drawTextInputModal(app, ctx, &lo);
            stats.modal_drawn = .text_input;
        },
        .move_picker => {
            drawMoveModal(app, ctx, &lo);
            stats.modal_drawn = .move_picker;
        },
        .delete_confirm => {
            drawDeleteModal(app, ctx, &lo);
            stats.modal_drawn = .delete_confirm;
        },
        .optimize_confirm => {
            drawOptimizeModal(app, ctx, &lo);
            stats.modal_drawn = .optimize_confirm;
        },
    }

    if (app.toast != .none and app.modal != .none) {
        drawToast(app, ctx, &lo);
        stats.toast_drawn = true;
    }

    return stats;
}

fn drawHeader(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    if (lo.header_bar.isEmpty()) return;
    ctx.surf.fillRect(lo.header_bar, th.surface);
    ui_gfx.drawRule(ctx.surf, 0, lo.header_bar.bottom() -| 1, lo.header_bar.w, th.border_strong, false);

    if (!lo.header_back_pill.isEmpty()) {
        ui_gfx.chrome.drawBackPill(ctx, lo.header_back_pill, "Back");
    }

    if (!lo.header_title.isEmpty()) {
        const role: ui_gfx.FontRole = if (lo.compact) .body else .heading;
        if (app.bulk_mode) {
            var tbuf: [32]u8 = undefined;
            const n = app.selectedCount();
            const title = if (n == 0)
                "Select Items"
            else
                std.fmt.bufPrint(&tbuf, "{d} Selected", .{n}) catch "Select Items";
            txt(ctx, lo.header_title, role, title, .left, th.ink, th.surface);
        } else {
            txt(ctx, lo.header_title, role, files_app.FilesApp.display_name, .left, th.ink, th.surface);
        }
    }

    if (!lo.header_new_pill.isEmpty()) {
        drawPillBtn(ctx, lo.header_new_pill, .caption, "New", true, app.sd_mounted, th.bg);
    }

    if (!lo.header_sort_pill.isEmpty()) {
        const lbl = if (lo.compact) app.sort_mode.shortLabel() else app.sort_mode.pillLabel();
        drawPillBtn(ctx, lo.header_sort_pill, .caption, lbl, false, true, th.bg);
    }
}

fn drawBreadcrumb(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    if (lo.breadcrumb_bar.isEmpty()) return;
    ctx.surf.fillRect(lo.breadcrumb_bar, th.bg);
    ui_gfx.drawRule(ctx.surf, 0, lo.breadcrumb_bar.bottom() -| 1, lo.breadcrumb_bar.w, th.border, false);

    if (!lo.breadcrumb_path.isEmpty()) {
        var raw_buf: [files_app.max_path_len + 16]u8 = undefined;
        var rw = ui_gfx.fmt.SliceWriter.init(&raw_buf);
        if (app.isAtRoot()) {
            rw.writeSlice("SD Card /");
        } else {
            rw.writeSlice("SD Card ");
            rw.writeSlice(app.currentPath());
        }
        var el_buf: [files_app.max_path_len + 20]u8 = undefined;
        const role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
        const path_txt = formatEllipsis(ctx.font(role), rw.written(), lo.breadcrumb_path.w, &el_buf);
        txt(ctx, lo.breadcrumb_path, role, path_txt, .left, th.ink, th.bg);
    }

    if (!lo.breadcrumb_select_pill.isEmpty()) {
        const sel_lbl = if (app.bulk_mode) "Done" else "Select";
        drawPillBtn(ctx, lo.breadcrumb_select_pill, .caption, sel_lbl, app.bulk_mode, app.sd_mounted, th.bg);
    }

    if (!lo.breadcrumb_up_pill.isEmpty()) {
        drawPillBtn(ctx, lo.breadcrumb_up_pill, .caption, "Up", false, !app.isAtRoot(), th.bg);
    }
}

fn drawQuickJumps(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    if (lo.quick_jump_bar.isEmpty()) return;
    ctx.surf.fillRect(lo.quick_jump_bar, th.surface);
    ui_gfx.drawRule(ctx.surf, 0, lo.quick_jump_bar.bottom() -| 1, lo.quick_jump_bar.w, th.border, false);

    const cur = app.currentPath();
    for (files_app.QuickJump.all, 0..) |qj, idx| {
        const chip = lo.quick_jump_chips[idx];
        if (chip.isEmpty()) continue;
        const active = std.mem.eql(u8, cur, qj.path());
        drawPillBtn(ctx, chip, .caption, qj.label(), active, true, th.bg);
    }
}

fn drawFileList(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) usize {
    const th = ctx.theme;
    const per_page = @max(lo.visible_row_count, 1);
    const start_idx = app.pageStartIndex(per_page);
    var drawn: usize = 0;

    for (lo.rows[0..lo.visible_row_count], 0..) |row, i| {
        const abs_idx = start_idx + i;
        if (abs_idx >= app.entry_count) break;
        const entry = &app.entries[abs_idx];
        const bulk_checked = app.bulk_mode and app.isIndexSelected(abs_idx);
        const modal_selected = (!app.bulk_mode and app.modal != .none and abs_idx == app.selected_entry_idx);
        const selected = bulk_checked or modal_selected;
        const card_bg = if (selected) th.surface_alt else th.surface;
        const card_border = if (selected) th.border_strong else th.border;

        ui_gfx.drawCardElevated(ctx.surf, row.card, th.radius_card, card_bg, card_border, if (selected) 2 else 1);
        if (selected) {
            ui_gfx.strokeRoundedRect(ctx.surf, row.card, th.radius_card, 2, th.border_strong);
        }

        if (app.bulk_mode) {
            if (bulk_checked and row.card.h > 20) {
                const bar_w: u16 = if (lo.compact) 4 else 6;
                const bar_r = Rect.init(row.card.x +| 4, row.card.y +| 10, bar_w, row.card.h -| 20);
                ui_gfx.fillRoundedRect(ctx.surf, bar_r, bar_w / 2, th.accent);
            }
            drawCheckbox(ctx, row.checkbox_rect, bulk_checked);
            drawEntryIcon(ctx, entry.kind, row.bulk_icon_rect, th.ink, card_bg);
            drawRowTexts(ctx, lo.compact, entry, row.bulk_name_rect, row.bulk_meta_rect, row.bulk_size_rect, card_bg);
        } else {
            drawEntryIcon(ctx, entry.kind, row.icon_rect, th.ink, card_bg);
            drawRowTexts(ctx, lo.compact, entry, row.name_rect, row.meta_rect, row.size_rect, card_bg);
            if (!row.action_btn.isEmpty()) {
                drawDotsActionBtn(ctx, row.action_btn);
            }
        }
        drawn += 1;
    }
    return drawn;
}

fn drawCheckbox(ctx: RenderCtx, r: Rect, checked: bool) void {
    if (r.w < 12 or r.h < 12) return;
    const th = ctx.theme;
    const rad: u16 = 6;
    if (checked) {
        ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.accent);
        const isz: u16 = r.w * 2 / 3;
        const ix: u16 = r.x +| (r.w -| isz) / 2;
        const iy: u16 = r.y +| (r.h -| isz) / 2;
        ui_gfx.drawIcon(ctx.surf, .check, ix, iy, isz, th.accent_fg, th.accent);
    } else {
        ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
    }
}

fn drawRowTexts(
    ctx: RenderCtx,
    compact: bool,
    entry: *const files_app.FileEntry,
    name_rect: Rect,
    meta_rect: Rect,
    size_rect: Rect,
    card_bg: Color,
) void {
    const th = ctx.theme;
    if (!name_rect.isEmpty()) {
        var name_buf: [files_app.max_name_len + 4]u8 = undefined;
        const role: ui_gfx.FontRole = if (compact) .caption else .body;
        const display = formatEllipsis(ctx.font(role), entry.name(), name_rect.w, &name_buf);
        txt(ctx, name_rect, role, display, .left, th.ink, card_bg);
    }

    var sz_buf: [24]u8 = undefined;
    const sz_str = files_app.formatSize(&sz_buf, entry.size_bytes, entry.is_dir);

    if (!meta_rect.isEmpty()) {
        var meta_buf: [48]u8 = undefined;
        const kind_lbl = if (entry.is_dir) "Folder" else entry.kind.label();
        const meta = if (!entry.is_dir and size_rect.isEmpty()) blk: {
            var mw = ui_gfx.fmt.SliceWriter.init(&meta_buf);
            mw.writeSlice(kind_lbl);
            mw.writeDotSep();
            mw.writeSlice(sz_str);
            break :blk mw.written();
        } else kind_lbl;
        txt(ctx, meta_rect, .caption, meta, .left, th.muted, card_bg);
    }

    if (!entry.is_dir and !size_rect.isEmpty()) {
        txt(ctx, size_rect, .caption, sz_str, .right, th.ink_soft, card_bg);
    }
}

fn drawEmptyState(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const ec = lo.empty_card;
    if (ec.isEmpty()) return;

    ui_gfx.drawCardElevated(ctx.surf, ec, th.radius_card, th.surface, th.border_strong, th.card_elevation);
    const icon_sz: u16 = if (lo.compact) 36 else 48;
    const icon_r = Rect.init(ec.x +| (ec.w -| icon_sz) / 2, ec.y +| 24, icon_sz, icon_sz);
    if (!app.sd_mounted) {
        ui_gfx.drawIcon(ctx.surf, .storage, icon_r.x, icon_r.y, icon_sz, th.ink, th.surface);
        txt(ctx, Rect.init(ec.x +| 16, icon_r.bottom() +| 16, ec.w -| 32, 40), .heading, "No SD card", .center, th.ink, th.surface);
        txt(ctx, Rect.init(ec.x +| 16, icon_r.bottom() +| 62, ec.w -| 32, 30), .caption, "Insert microSD to browse files", .center, th.muted, th.surface);
    } else {
        drawEntryIcon(ctx, .dir, icon_r, th.ink, th.surface);
        txt(ctx, Rect.init(ec.x +| 16, icon_r.bottom() +| 16, ec.w -| 32, 40), .heading, "Empty folder", .center, th.ink, th.surface);
        var sub_buf: [files_app.max_path_len + 24]u8 = undefined;
        const sub = std.fmt.bufPrint(&sub_buf, "{s} has 0 items", .{app.currentPath()}) catch "0 items";
        txt(ctx, Rect.init(ec.x +| 16, icon_r.bottom() +| 62, ec.w -| 32, 30), .caption, sub, .center, th.muted, th.surface);
    }
}

fn drawFooter(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    if (lo.footer_bar.isEmpty()) return;
    ctx.surf.fillRect(lo.footer_bar, th.surface);
    ui_gfx.drawRule(ctx.surf, 0, lo.footer_bar.y, lo.footer_bar.w, th.border_strong, false);

    if (app.bulk_mode) {
        drawBulkActionBar(app, ctx, lo);
        return;
    }

    const per_page = @max(lo.visible_row_count, 1);
    const total_pages = files_app.FilesApp.pageCountFor(app.entry_count, per_page);
    const cur_page = @min(app.page_index, total_pages - 1);
    const show_pager = total_pages > 1;

    if (show_pager) {
        drawPillBtn(ctx, lo.footer_prev_pill, .caption, "Prev", false, cur_page > 0, th.bg);
        drawPillBtn(ctx, lo.footer_next_pill, .caption, "Next", false, cur_page + 1 < total_pages, th.bg);
    }

    if (!lo.footer_page_label.isEmpty()) {
        var buf: [40]u8 = undefined;
        const lbl = if (!app.sd_mounted)
            "No SD card"
        else if (show_pager)
            std.fmt.bufPrint(&buf, "Page {d} of {d}", .{ cur_page + 1, total_pages }) catch "Page 1"
        else if (app.entry_count == 1)
            "1 item"
        else
            std.fmt.bufPrint(&buf, "{d} items", .{app.entry_count}) catch "0 items";
        txt(ctx, lo.footer_page_label, .caption, lbl, .center, th.ink, th.surface);
    }
}

fn drawBulkActionBar(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const sel_n = app.selectedCount();
    const opt_n = app.selectedOptimizableCount();
    const all_selected = app.entry_count > 0 and sel_n == app.entry_count;

    const all_lbl = if (all_selected) "None" else "All";
    drawPillBtn(ctx, lo.bulk_all_btn, .caption, all_lbl, false, app.entry_count > 0, th.bg);

    var mv_buf: [24]u8 = undefined;
    const mv_lbl = std.fmt.bufPrint(&mv_buf, "Move ({d})", .{sel_n}) catch "Move";
    drawPillBtn(ctx, lo.bulk_move_btn, .caption, mv_lbl, false, sel_n > 0, th.bg);

    var opt_buf: [28]u8 = undefined;
    const opt_full = std.fmt.bufPrint(&opt_buf, "Optimize ({d})", .{opt_n}) catch "Optimize";
    var opt_short_buf: [20]u8 = undefined;
    const opt_lbl = if (lo.compact and ui_gfx.measureText(ctx.font(.caption), opt_full) + 10 > lo.bulk_opt_btn.w)
        (std.fmt.bufPrint(&opt_short_buf, "Opt ({d})", .{opt_n}) catch "Opt")
    else
        opt_full;
    drawPillBtn(ctx, lo.bulk_opt_btn, .caption, opt_lbl, false, opt_n > 0, th.bg);

    var del_buf: [24]u8 = undefined;
    const del_full = std.fmt.bufPrint(&del_buf, "Delete ({d})", .{sel_n}) catch "Delete";
    var del_short_buf: [20]u8 = undefined;
    const del_lbl = if (lo.compact and ui_gfx.measureText(ctx.font(.caption), del_full) + 10 > lo.bulk_delete_btn.w)
        (std.fmt.bufPrint(&del_short_buf, "Del ({d})", .{sel_n}) catch "Del")
    else
        del_full;
    drawPillBtn(ctx, lo.bulk_delete_btn, .caption, del_lbl, false, sel_n > 0, th.bg);

    drawPillBtn(ctx, lo.bulk_done_btn, .caption, "Done", true, true, th.bg);
}

fn drawToast(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    if (lo.toast_rect.isEmpty() or app.toast == .none) return;
    const th = ctx.theme;
    const tr = lo.toast_rect;
    const rad = @min(th.radius_pill, tr.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, tr, rad, th.accent);
    ui_gfx.strokeRoundedRect(ctx.surf, tr, rad, 2, th.border_strong);
    txt(ctx, tr.insetXY(14, 0), .caption, app.toastText(), .center, th.accent_fg, th.accent);
}

fn drawDotsActionBtn(ctx: RenderCtx, r: Rect) void {
    if (r.w < 24 or r.h < 16) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
    const cx: i32 = @as(i32, r.x) + @as(i32, r.w / 2);
    const cy: i32 = @as(i32, r.y) + @as(i32, r.h / 2);
    const step: i32 = if (r.w >= 60) 11 else 8;
    const dot_r: i32 = if (r.w >= 60) 3 else 2;
    ui_gfx.fillCircleAA(ctx.surf, cx - step, cy, dot_r, th.ink, th.bg);
    ui_gfx.fillCircleAA(ctx.surf, cx, cy, dot_r, th.ink, th.bg);
    ui_gfx.fillCircleAA(ctx.surf, cx + step, cy, dot_r, th.ink, th.bg);
}

fn drawModalFrame(ctx: RenderCtx, card: Rect) void {
    const th = ctx.theme;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    // Sparse 31% Bayer scrim across entire viewport (including rounded card outer corners)
    ui_gfx.fillRectScrim(ctx.surf, Rect.init(0, 0, w, h));

    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.border_strong, 3);
    ui_gfx.strokeRoundedRect(ctx.surf, card, th.radius_card, 3, th.border_strong);
}

fn drawActionSheet(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const is_opt = app.isSelectedEntryOptimizable();
    const card = if (is_opt) lo.sheet_opt_card else lo.sheet_card;
    const title_r = if (is_opt) lo.sheet_opt_title else lo.sheet_title;
    const sub_r = if (is_opt) lo.sheet_opt_subtitle else lo.sheet_subtitle;
    const div_y = if (is_opt) lo.sheet_opt_divider_y else lo.sheet_divider_y;
    if (card.isEmpty()) return;
    const th = ctx.theme;
    drawModalFrame(ctx, card);

    const entry = app.selectedEntry();
    const is_dir = if (entry) |e| e.is_dir else false;

    if (!title_r.isEmpty()) {
        var nbuf: [files_app.max_name_len + 4]u8 = undefined;
        const title = if (entry) |e|
            formatEllipsis(ctx.font(.body), e.name(), title_r.w, &nbuf)
        else
            "Item Actions";
        txt(ctx, title_r, .body, title, .center, th.ink, th.bg);
    }
    if (!sub_r.isEmpty()) {
        var sz_buf: [24]u8 = undefined;
        const sub = if (entry) |e|
            (if (e.is_dir) "Folder" else files_app.formatSize(&sz_buf, e.size_bytes, false))
        else
            "";
        txt(ctx, sub_r, .caption, sub, .center, th.muted, th.bg);
    }

    if (div_y > card.y and div_y < card.bottom()) {
        const pad_x: u16 = if (lo.compact) 18 else 28;
        ui_gfx.drawRule(ctx.surf, card.x +| pad_x, div_y, card.w -| (pad_x *| 2), th.border, false);
    }

    const labels = [7][]const u8{
        if (is_dir) "Open Folder" else "Open",
        "Rename",
        "Move",
        "Delete",
        "Info",
        "Cancel",
        "Optimize (.RBOOK)",
    };
    const btn_count: usize = if (is_opt) 7 else 6;
    for (0..btn_count) |i| {
        const btn = if (is_opt) lo.sheet_opt_btns[i] else lo.sheet_btns[i];
        if (btn.isEmpty()) continue;
        if (i == 0) {
            drawPillBtn(ctx, btn, .body, labels[i], true, true, th.bg);
        } else if (i == 6) {
            // Prominent outlined Optimize (.RBOOK) action for .EPUB / .CBZ files
            const rad = @min(th.radius_pill, btn.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, btn, rad, th.bg);
            ui_gfx.strokeRoundedRect(ctx.surf, btn, rad, 2, th.border_strong);
            txt(ctx, btn.insetXY(8, 0), .body, labels[i], .center, th.ink, th.bg);
        } else if (i == 3) {
            // Visually separated destructive Delete action with trash icon + bold outline
            const rad = @min(th.radius_pill, btn.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, btn, rad, th.bg);
            ui_gfx.strokeRoundedRect(ctx.surf, btn, rad, 2, th.border_strong);
            const isz: u16 = if (lo.compact) 18 else 22;
            const tw = ui_gfx.measureText(ctx.font(.body), labels[i]);
            const gw = @min(isz +| 10 +| tw, btn.w -| 16);
            const gx = btn.x +| (btn.w -| gw) / 2;
            ui_gfx.drawIcon(ctx.surf, .trash, gx, btn.y +| (btn.h -| isz) / 2, isz, th.ink, th.bg);
            txt(ctx, Rect.init(gx +| isz +| 10, btn.y, btn.right() -| (gx +| isz +| 18), btn.h), .body, labels[i], .left, th.ink, th.bg);
        } else if (i == 5) {
            // Secondary Cancel styling separated by 12px top gap
            const rad = @min(th.radius_pill, btn.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, btn, rad, th.bg);
            ui_gfx.strokeRoundedRect(ctx.surf, btn, rad, 1, th.border);
            txt(ctx, btn.insetXY(8, 0), .body, labels[i], .center, th.muted, th.bg);
        } else {
            const rad = @min(th.radius_pill, btn.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, btn, rad, th.surface);
            ui_gfx.strokeRoundedRect(ctx.surf, btn, rad, 1, th.border_strong);
            txt(ctx, btn.insetXY(8, 0), .body, labels[i], .center, th.ink, th.surface);
        }
    }
}

fn drawInfoModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    if (lo.info_card.isEmpty()) return;
    const th = ctx.theme;
    drawModalFrame(ctx, lo.info_card);

    const entry = app.selectedEntry();
    const is_dir = if (entry) |e| e.is_dir else false;
    txt(ctx, lo.info_title, .heading, if (is_dir) "FOLDER INFO" else "FILE INFO", .center, th.ink, th.bg);

    if (entry) |e| {
        var name_buf: [files_app.max_name_len + 12]u8 = undefined;
        var path_raw: [files_app.max_path_len]u8 = undefined;
        var path_buf: [files_app.max_path_len + 12]u8 = undefined;
        var type_buf: [48]u8 = undefined;
        var sz_raw: [24]u8 = undefined;
        var sz_buf: [64]u8 = undefined;

        const full_path = files_app.joinPath(app.currentPath(), e.name(), &path_raw);
        const type_line = if (e.kind.targetAppId()) |aid|
            std.fmt.bufPrint(&type_buf, "Type: {s} ({s})", .{ e.kind.label(), aid }) catch e.kind.label()
        else
            std.fmt.bufPrint(&type_buf, "Type: {s}", .{e.kind.label()}) catch e.kind.label();
        const sz_str = files_app.formatSize(&sz_raw, e.size_bytes, e.is_dir);
        const size_line = if (e.is_dir)
            "Size: Directory"
        else
            std.fmt.bufPrint(&sz_buf, "Size: {s} ({d} B)", .{ sz_str, e.size_bytes }) catch sz_str;

        const rows = [4][]const u8{
            formatEllipsis(ctx.font(.caption), e.name(), lo.info_rows[0].w, &name_buf),
            formatEllipsis(ctx.font(.caption), full_path, lo.info_rows[1].w, &path_buf),
            type_line,
            size_line,
        };
        for (lo.info_rows, 0..) |rr, i| {
            if (rr.isEmpty()) continue;
            txt(ctx, rr, .caption, rows[i], .left, if (i == 0) th.ink else th.muted, th.bg);
        }
    }

    drawPillBtn(ctx, lo.info_close_btn, .body, "Close", true, true, th.bg);
}

fn drawTextInputModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    if (lo.input_card.isEmpty()) return;
    const th = ctx.theme;
    drawModalFrame(ctx, lo.input_card);

    const title = switch (app.input_purpose) {
        .new_folder => "NEW FOLDER",
        .rename_entry => "RENAME ITEM",
    };
    txt(ctx, lo.input_title, .body, title, .center, th.ink, th.bg);

    if (!lo.input_field.isEmpty()) {
        const f = lo.input_field;
        ui_gfx.fillRoundedRect(ctx.surf, f, 8, th.surface);
        ui_gfx.strokeRoundedRect(ctx.surf, f, 8, 2, th.border_strong);
        var buf: [files_app.max_name_len + 4]u8 = undefined;
        const raw = app.inputText();
        const shown = if (raw.len == 0)
            "Type name..."
        else blk: {
            const n = @min(raw.len, files_app.max_name_len);
            @memcpy(buf[0..n], raw[0..n]);
            buf[n] = '_';
            break :blk buf[0 .. n + 1];
        };
        const fg = if (raw.len == 0) th.muted else th.ink;
        txt(ctx, f.insetXY(14, 0), .body, shown, .left, fg, th.surface);
    }

    for (0..files_layout.keypad_rows) |ri| {
        for (0..files_layout.keypad_cols) |ci| {
            const kr = lo.keypad_keys[ri][ci];
            if (kr.isEmpty()) continue;
            const ch = files_layout.keypad_chars[ri][ci];
            const key_lbl: []const u8 = if (ch == ' ') "SP" else &[_]u8{ch};
            ui_gfx.fillRoundedRect(ctx.surf, kr, 6, th.surface);
            ui_gfx.strokeRoundedRect(ctx.surf, kr, 6, 1, th.border_strong);
            txt(ctx, kr, .caption, key_lbl, .center, th.ink, th.surface);
        }
    }

    drawPillBtn(ctx, lo.input_clear_btn, .caption, "CLR", false, true, th.surface);
    drawPillBtn(ctx, lo.input_del_btn, .caption, "DEL", false, true, th.surface);
    drawPillBtn(ctx, lo.input_cancel_btn, .caption, "Cancel", false, true, th.bg);
    drawPillBtn(ctx, lo.input_confirm_btn, .caption, "Save", true, true, th.bg);
}

fn drawMoveModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    if (lo.move_card.isEmpty()) return;
    const th = ctx.theme;
    drawModalFrame(ctx, lo.move_card);

    txt(ctx, lo.move_title, .body, "MOVE TO FOLDER", .center, th.ink, th.bg);
    if (!lo.move_subtitle.isEmpty()) {
        var bulk_sub_buf: [32]u8 = undefined;
        const sub = if (app.bulk_move_pending) blk: {
            const n = app.selectedCount();
            break :blk if (n == 1)
                "1 item selected"
            else
                std.fmt.bufPrint(&bulk_sub_buf, "{d} items selected", .{n}) catch "Items selected";
        } else if (app.selectedEntry()) |e| e.name() else "";
        var sbuf: [files_app.max_name_len + 4]u8 = undefined;
        const shown = formatEllipsis(ctx.font(.caption), sub, lo.move_subtitle.w, &sbuf);
        txt(ctx, lo.move_subtitle, .caption, shown, .center, th.muted, th.bg);
    }

    const per_page = @max(lo.move_visible_count, 1);
    const total_pages = files_app.FilesApp.pageCountFor(app.move_target_count, per_page);
    const page = @min(app.move_page_index, total_pages - 1);
    const start = page * per_page;

    for (lo.move_rows[0..lo.move_visible_count], 0..) |rr, i| {
        const idx = start + i;
        if (idx >= app.move_target_count) break;
        const sel = idx == app.move_selected_idx;
        const row_bg = if (sel) th.accent else th.surface;
        const row_fg = if (sel) th.accent_fg else th.ink;
        ui_gfx.fillRoundedRect(ctx.surf, rr, 8, row_bg);
        ui_gfx.strokeRoundedRect(ctx.surf, rr, 8, if (sel) 2 else 1, th.border_strong);

        var pbuf: [files_app.max_path_len + 4]u8 = undefined;
        const path_lbl = formatEllipsis(ctx.font(.caption), app.move_targets[idx].path(), rr.w -| 48, &pbuf);
        txt(ctx, rr.insetXY(14, 0), .caption, path_lbl, .left, row_fg, row_bg);
        if (sel and rr.w >= 48) {
            ui_gfx.drawIcon(ctx.surf, .check, rr.right() -| 30, rr.y +| (rr.h -| 18) / 2, 18, row_fg, row_bg);
        }
    }

    if (total_pages > 1) {
        drawPillBtn(ctx, lo.move_prev_btn, .caption, "Prev", false, page > 0, th.bg);
        drawPillBtn(ctx, lo.move_next_btn, .caption, "Next", false, page + 1 < total_pages, th.bg);
        var pbuf: [24]u8 = undefined;
        const plbl = std.fmt.bufPrint(&pbuf, "{d}/{d}", .{ page + 1, total_pages }) catch "1/1";
        txt(ctx, lo.move_page_label, .caption, plbl, .center, th.muted, th.bg);
    }

    drawPillBtn(ctx, lo.move_cancel_btn, .caption, "Cancel", false, true, th.bg);
    drawPillBtn(ctx, lo.move_confirm_btn, .caption, "Move Here", true, app.move_target_count > 0, th.bg);
}

fn drawDeleteModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    if (lo.delete_card.isEmpty()) return;
    const th = ctx.theme;
    drawModalFrame(ctx, lo.delete_card);

    if (app.bulk_delete_pending) {
        const n = app.selectedCount();
        var tbuf: [36]u8 = undefined;
        const title = if (n == 1)
            "Delete 1 item?"
        else
            std.fmt.bufPrint(&tbuf, "Delete {d} items?", .{n}) catch "Delete items?";
        txt(ctx, lo.delete_title, .heading, title, .center, th.ink, th.bg);
        if (!lo.delete_target_rect.isEmpty()) {
            var pbuf: [files_app.max_path_len + 24]u8 = undefined;
            const raw = std.fmt.bufPrint(&pbuf, "In {s}", .{app.currentPath()}) catch app.currentPath();
            var ebuf: [files_app.max_path_len + 28]u8 = undefined;
            const shown = formatEllipsis(ctx.font(.body), raw, lo.delete_target_rect.w, &ebuf);
            txt(ctx, lo.delete_target_rect, .body, shown, .center, th.ink, th.bg);
        }
        if (!lo.delete_warn_rect.isEmpty()) {
            txt(ctx, lo.delete_warn_rect, .caption, "This cannot be undone.", .center, th.muted, th.bg);
        }
        drawPillBtn(ctx, lo.delete_cancel_btn, .body, "Cancel", false, true, th.bg);
        drawPillBtn(ctx, lo.delete_confirm_btn, .body, "Delete All", true, true, th.bg);
        return;
    }

    const entry = app.selectedEntry();
    const is_dir = if (entry) |e| e.is_dir else false;
    txt(ctx, lo.delete_title, .heading, if (is_dir) "DELETE FOLDER?" else "DELETE FILE?", .center, th.ink, th.bg);

    if (!lo.delete_target_rect.isEmpty()) {
        var nbuf: [files_app.max_name_len + 4]u8 = undefined;
        const name = if (entry) |e|
            formatEllipsis(ctx.font(.body), e.name(), lo.delete_target_rect.w, &nbuf)
        else
            "";
        txt(ctx, lo.delete_target_rect, .body, name, .center, th.ink, th.bg);
    }
    if (!lo.delete_warn_rect.isEmpty()) {
        txt(ctx, lo.delete_warn_rect, .caption, "This cannot be undone.", .center, th.muted, th.bg);
    }

    drawPillBtn(ctx, lo.delete_cancel_btn, .body, "Cancel", false, true, th.bg);
    drawPillBtn(ctx, lo.delete_confirm_btn, .body, "Delete", true, true, th.bg);
}

fn drawOptimizeModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    if (lo.opt_card.isEmpty()) return;
    const th = ctx.theme;
    drawModalFrame(ctx, lo.opt_card);

    const title_role: ui_gfx.FontRole = if (lo.compact) .body else .heading;
    var tbuf: [40]u8 = undefined;
    const title = if (app.optimize_bulk_pending) blk: {
        const n = app.selectedOptimizableCount();
        break :blk if (n == 1)
            "Optimize 1 Book?"
        else
            std.fmt.bufPrint(&tbuf, "Optimize {d} Books?", .{n}) catch "Optimize Books?";
    } else "Optimize to .RBOOK?";
    txt(ctx, lo.opt_title, title_role, title, .center, th.ink, th.bg);

    if (!lo.opt_target_rect.isEmpty()) {
        const target_role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
        var sbuf: [files_app.max_name_len + 32]u8 = undefined;
        const raw = if (app.optimize_bulk_pending) blk: {
            const n = app.selectedOptimizableCount();
            break :blk std.fmt.bufPrint(&sbuf, "{d} EPUB/CBZ file(s) selected", .{n}) catch "EPUB/CBZ selected";
        } else if (app.selectedEntry()) |e| e.name() else "";
        var ebuf: [files_app.max_name_len + 36]u8 = undefined;
        const shown = formatEllipsis(ctx.font(target_role), raw, lo.opt_target_rect.w, &ebuf);
        txt(ctx, lo.opt_target_rect, target_role, shown, .center, th.ink_soft, th.bg);
    }

    if (!lo.opt_warn_rect.isEmpty()) {
        ui_gfx.fillRoundedRect(ctx.surf, lo.opt_warn_rect, 10, th.surface);
        ui_gfx.strokeRoundedRect(ctx.surf, lo.opt_warn_rect, 10, 2, th.border_strong);
        const warn_msg = "Destructive: Converts to 4-bit grayscale .RBOOK (1072x1448) and replaces the original file(s). Original color and resolution cannot be recovered.";
        _ = ui_gfx.drawTextWrapped(
            ctx.surf,
            ctx.font(.caption),
            lo.opt_warn_rect.insetXY(14, 10),
            warn_msg,
            .left,
            th.ink,
            th.surface,
            4,
        );
    }

    if (!lo.opt_safe_rect.isEmpty()) {
        const safe_msg = "Safe atomic replace: originals stay intact if space runs out or verification fails.";
        _ = ui_gfx.drawTextWrapped(
            ctx.surf,
            ctx.font(.caption),
            lo.opt_safe_rect.insetXY(4, 2),
            safe_msg,
            .center,
            th.muted,
            th.bg,
            4,
        );
    }

    const btn_role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
    drawPillBtn(ctx, lo.opt_cancel_btn, btn_role, "Cancel", false, true, th.bg);
    drawPillBtn(ctx, lo.opt_confirm_btn, btn_role, "Optimize & Replace", true, true, th.bg);
}

const ContrastStats = struct {
    min_g4: u4,
    max_g4: u4,

    fn span(self: ContrastStats) u8 {
        return @as(u8, self.max_g4) - @as(u8, self.min_g4);
    }
};

fn measureRectContrast(surf: *const Surface, r: Rect) ContrastStats {
    const c = r.clamp(surf.width(), surf.height());
    var min_v: u4 = 15;
    var max_v: u4 = 0;
    var y: u16 = c.y;
    while (y < c.bottom()) : (y += 1) {
        var x: u16 = c.x;
        while (x < c.right()) : (x += 1) {
            const g = surf.getPixel(x, y).toGray4();
            if (g < min_v) min_v = g;
            if (g > max_v) max_v = g;
        }
    }
    return .{ .min_g4 = min_v, .max_g4 = max_v };
}

const RenderFixtureFs = struct {
    mounted: bool = true,
    empty_books: bool = false,

    fn listDir(ctx: ?*anyopaque, dir_path: []const u8, out: []files_app.FileEntry) files_app.FileError!usize {
        const self: *RenderFixtureFs = @ptrCast(@alignCast(ctx.?));
        if (!self.mounted) return error.SdNotMounted;
        if (std.mem.eql(u8, dir_path, "/BOOKS")) {
            if (self.empty_books) return 0;
            out[0] = files_app.FileEntry.init("Dune_Frank_Herbert_Special_Collector_Edition.EPUB", 145_408, false);
            out[1] = files_app.FileEntry.init("Notes.TXT", 2_048, false);
            return 2;
        }
        out[0] = files_app.FileEntry.init("BOOKS", 0, true);
        out[1] = files_app.FileEntry.init("MUSIC", 0, true);
        out[2] = files_app.FileEntry.init("EXTRA_SUBDIR", 0, true);
        out[3] = files_app.FileEntry.init("Very_Long_Editorial_Anthology_Title_Volume_One.EPUB", 145_408, false);
        out[4] = files_app.FileEntry.init("KindOfBlue_96kHz.FLAC", 48_120_000, false);
        out[5] = files_app.FileEntry.init("IMG_0042.PGM", 524_288, false);
        out[6] = files_app.FileEntry.init("Chess.FWAPP", 65_536, false);
        out[7] = files_app.FileEntry.init("README.MD", 3_200, false);
        out[8] = files_app.FileEntry.init("Archive_01.TXT", 10_240, false);
        out[9] = files_app.FileEntry.init("Archive_02.TXT", 10_240, false);
        out[10] = files_app.FileEntry.init("Archive_03.TXT", 10_240, false);
        out[11] = files_app.FileEntry.init("Archive_04.TXT", 10_240, false);
        return 12;
    }
};

test "files renderer epaper_light contrast tests across root, subfolder, modals, empty SD, and errors" {
    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 1072, .h = 1408 },
        .{ .w = 480, .h = 800 },
    };

    var fs = RenderFixtureFs{};
    var app = files_app.FilesApp.init();
    app.attachFileOps(.{ .ctx = &fs, .list_dir = RenderFixtureFs.listDir });

    for (viewports) |vp| {
        const fb_len = Surface.bytesPerRow(vp.w, .gray4) * vp.h;
        const fb = try std.testing.allocator.alloc(u8, fb_len);
        defer std.testing.allocator.free(fb);

        const th: *const Theme = &Theme.epaper_light;
        var surf = Surface.init(vp.w, vp.h, fb, .gray4);
        const ctx = RenderCtx{ .surf = &surf, .theme = th };
        const lo = Layout.compute(vp.w, vp.h, th);

        // 1. Root directory populated (multi-page)
        fs.mounted = true;
        fs.empty_books = false;
        app.onEnter();
        app.handleAction(.{ .quick_jump = .root });
        app.handleAction(.dismiss_toast);
        const st_root = Renderer.draw(&app, ctx);
        try std.testing.expect(st_root.rows_drawn >= 5);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        try std.testing.expect(measureRectContrast(&surf, lo.header_bar).span() >= 10);
        try std.testing.expect(measureRectContrast(&surf, lo.rows[0].card).span() >= 10);
        try std.testing.expect(measureRectContrast(&surf, lo.footer_bar).span() >= 10);
        const bg_px = surf.getPixel(lo.list_area.x + 2, lo.list_area.y + 2).toGray4();
        try std.testing.expect(bg_px >= 13);
        const crc_root = surf.crc32();

        // 2. Subfolder (/BOOKS)
        app.handleAction(.{ .quick_jump = .books });
        const st_sub = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(@as(usize, 2), st_sub.rows_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.breadcrumb_bar).span() >= 10);
        try std.testing.expect(surf.crc32() != crc_root);

        // 3. Action Sheet modal + Info modal
        app.handleAction(.{ .open_action_sheet = 0 });
        const st_sheet = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.action_sheet, st_sheet.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.sheet_card).span() >= 12);
        const crc_sheet = surf.crc32();

        app.handleAction(.action_sheet_info);
        const st_info = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.info_sheet, st_info.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.info_card).span() >= 12);
        try std.testing.expect(surf.crc32() != crc_sheet);
        app.handleAction(.info_close);

        // 4. Rename / New Folder input modal
        app.handleAction(.{ .open_action_sheet = 0 });
        app.handleAction(.action_sheet_rename);
        const st_input = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.text_input, st_input.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.input_card).span() >= 12);
        try std.testing.expect(surf.crc32() != crc_sheet);
        app.handleAction(.text_input_cancel);

        // 5. Move folder picker modal
        app.handleAction(.{ .quick_jump = .root });
        app.handleAction(.{ .open_action_sheet = 3 });
        app.handleAction(.action_sheet_move);
        const st_move = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.move_picker, st_move.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.move_card).span() >= 12);
        const crc_move = surf.crc32();
        app.handleAction(.move_cancel);

        // 6. Delete confirmation modal
        app.handleAction(.{ .open_action_sheet = 3 });
        app.handleAction(.action_sheet_delete);
        const st_del = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.delete_confirm, st_del.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.delete_card).span() >= 12);
        try std.testing.expect(surf.crc32() != crc_move);
        app.handleAction(.delete_cancel);

        // 6b. Bulk mode rows + Bulk Action Bar + Bulk Delete + Optimize Confirmation modal
        app.enterBulkMode();
        app.toggleSelectIndex(0);
        app.toggleSelectIndex(app.entry_count - 1); // Very_Long...EPUB
        const st_bulk = Renderer.draw(&app, ctx);
        try std.testing.expect(st_bulk.rows_drawn >= 5);
        try std.testing.expect(measureRectContrast(&surf, lo.rows[0].checkbox_rect).span() >= 12);
        try std.testing.expect(measureRectContrast(&surf, lo.footer_bar).span() >= 12);
        const crc_bulk = surf.crc32();

        app.startBulkDelete();
        const st_bdel = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.delete_confirm, st_bdel.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.delete_card).span() >= 12);
        try std.testing.expect(surf.crc32() != crc_bulk);
        app.handleAction(.delete_cancel);

        app.startBulkOptimize();
        const st_opt = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.optimize_confirm, st_opt.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.opt_card).span() >= 12);
        try std.testing.expect(measureRectContrast(&surf, lo.opt_warn_rect).span() >= 10);
        try std.testing.expect(surf.crc32() != crc_bulk);
        app.handleAction(.optimize_cancel);
        app.exitBulkMode();

        // 7. Empty folder state
        fs.empty_books = true;
        app.handleAction(.{ .quick_jump = .books });
        const st_empty_dir = Renderer.draw(&app, ctx);
        try std.testing.expect(st_empty_dir.empty_state_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.empty_card).span() >= 10);

        // 8. Empty SD / detached + error toast state
        fs.mounted = false;
        app.handleAction(.refresh);
        const st_no_sd = Renderer.draw(&app, ctx);
        try std.testing.expect(st_no_sd.empty_state_drawn);
        try std.testing.expect(st_no_sd.toast_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.empty_card).span() >= 10);
        try std.testing.expect(measureRectContrast(&surf, lo.toast_rect).span() >= 12);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}

test "files renderer formatEllipsis prevents overflow and survives narrow fault canvases" {
    var buf: [64]u8 = undefined;
    const long_name = "An_Extremely_Long_Filename_That_Must_Be_Middle_Elided_Cleanly.EPUB";
    const fitted = formatEllipsis(.sans_24, long_name, 180, &buf);
    try std.testing.expect(ui_gfx.measureText(.sans_24, fitted) <= 180);
    try std.testing.expect(std.mem.endsWith(u8, fitted, ".EPUB"));
    try std.testing.expect(std.mem.indexOf(u8, fitted, "...") != null);

    var app = files_app.FilesApp.init();
    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
    };
    for (dims) |d| {
        const fb = try std.testing.allocator.alloc(u8, Surface.bytesPerRow(d.w, .gray4) * d.h);
        defer std.testing.allocator.free(fb);
        var surf = Surface.init(d.w, d.h, fb, .gray4);
        _ = Renderer.draw(&app, .{ .surf = &surf, .theme = &Theme.epaper_light });
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}
