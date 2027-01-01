//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Editorial E-Ink renderer for the File Explorer app (`files`).
//! Built strictly on `ui_gfx` (`Surface`, `Color`, `Rect`, `Theme`, `RenderCtx`,
//! baked 4-bit AA fonts, vector primitives & icons) with single-source geometry
//! from `src/apps/files/layout.zig` and zero heap allocation.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const files_app = @import("app.zig");
const features = @import("features.zig");
const files_layout = @import("layout.zig");
const modals = @import("render_modals.zig");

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
    clipboard_drawn: bool = false,
};

pub const Renderer = struct {
    pub const draw = renderDraw;
};

pub const draw = renderDraw;

/// Local middle/end ellipsis helper guaranteeing pixel width `<= max_w`
/// without overflowing narrow rows.
pub fn formatEllipsis(font_id: ui_gfx.FontId, text: []const u8, max_w: u16, out: []u8) []const u8 {
    if (text.len == 0 or max_w == 0) return "";
    if (ui_gfx.measureText(font_id, text) <= max_w) return text;

    const ell = "...";
    const ell_w = ui_gfx.measureText(font_id, ell);
    if (max_w <= ell_w or out.len < ell.len) return ell[0..@min(ell.len, out.len)];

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

pub fn drawPillBtn(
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
        txt(ctx, r.insetXY(4, 0), role, label, .center, th.muted, th.surface);
        return;
    }
    const fill_c = if (filled) th.accent else bg_surface;
    const fg_c = if (filled) th.accent_fg else th.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
    txt(ctx, r.insetXY(4, 0), role, label, .center, fg_c, fill_c);
}

pub fn drawCheckbox(ctx: RenderCtx, r: Rect, checked: bool) void {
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

    const clip_active = app.clipboard.isActive();
    const lo = Layout.computeForApp(w, h, ctx.theme, clip_active);
    drawHeader(app, ctx, &lo);
    drawBreadcrumb(app, ctx, &lo);
    drawQuickJumps(app, ctx, &lo);
    drawFilterOrSearchBar(app, ctx, &lo);

    if (clip_active and !lo.clipboard_bar.isEmpty()) {
        drawClipboardBar(app, ctx, &lo);
        stats.clipboard_drawn = true;
    }

    if (!app.sd_mounted or app.visibleCount() == 0) {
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
            modals.drawActionSheet(app, ctx, &lo);
            stats.modal_drawn = .action_sheet;
        },
        .info_sheet => {
            modals.drawInfoModal(app, ctx, &lo);
            stats.modal_drawn = .info_sheet;
        },
        .text_input => {
            modals.drawTextInputModal(app, ctx, &lo);
            stats.modal_drawn = .text_input;
        },
        .move_picker => {
            modals.drawMoveModal(app, ctx, &lo);
            stats.modal_drawn = .move_picker;
        },
        .delete_confirm => {
            modals.drawDeleteModal(app, ctx, &lo);
            stats.modal_drawn = .delete_confirm;
        },
        .optimize_confirm => {
            modals.drawOptimizeModal(app, ctx, &lo);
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
        ui_gfx.chrome.drawBackPill(ctx, lo.header_back_pill, "Home");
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

    if (!lo.header_search_pill.isEmpty()) {
        const s_lbl = if (lo.compact) "Find" else "Search";
        drawPillBtn(ctx, lo.header_search_pill, .caption, s_lbl, app.isSearchBarVisible(), app.sd_mounted, th.bg);
    }

    if (!lo.header_new_pill.isEmpty()) {
        drawPillBtn(ctx, lo.header_new_pill, .caption, "New", true, app.sd_mounted, th.bg);
    }

    if (!lo.header_sort_pill.isEmpty()) {
        const lbl = if (lo.compact) app.sort_mode.shortLabel() else app.sort_mode.pillLabelWithDir(app.sort_asc);
        drawPillBtn(ctx, lo.header_sort_pill, .caption, lbl, false, true, th.bg);
    }

    if (!lo.header_sort_dir_pill.isEmpty()) {
        const dir_lbl = if (app.sort_asc) "^" else "v";
        drawPillBtn(ctx, lo.header_sort_dir_pill, .caption, dir_lbl, false, true, th.bg);
    }
}

fn drawBreadcrumb(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    if (lo.breadcrumb_bar.isEmpty()) return;
    ctx.surf.fillRect(lo.breadcrumb_bar, th.bg);
    ui_gfx.drawRule(ctx.surf, 0, lo.breadcrumb_bar.bottom() -| 1, lo.breadcrumb_bar.w, th.border, false);

    if (!lo.breadcrumb_select_pill.isEmpty()) {
        const sel_lbl = if (app.bulk_mode) "Done" else "Select";
        drawPillBtn(ctx, lo.breadcrumb_select_pill, .caption, sel_lbl, app.bulk_mode, app.sd_mounted, th.bg);
    }

    if (app.bulk_mode) {
        if (!lo.bulk_breadcrumb_path.isEmpty()) {
            var el_buf: [files_app.max_path_len + 16]u8 = undefined;
            const role: ui_gfx.FontRole = .caption;
            const shown = formatEllipsis(ctx.font(role), app.currentPath(), lo.bulk_breadcrumb_path.w, &el_buf);
            txt(ctx, lo.bulk_breadcrumb_path, role, shown, .left, th.ink, th.bg);
        }
        const per_page = @max(lo.visible_row_count, 1);
        const total_pages = files_app.FilesApp.pageCountFor(app.visibleCount(), per_page);
        const cur_page = @min(app.page_index, total_pages - 1);
        drawPillBtn(ctx, lo.bulk_prev_btn, .caption, "<", false, cur_page > 0, th.bg);
        drawPillBtn(ctx, lo.bulk_next_btn, .caption, ">", false, cur_page + 1 < total_pages, th.bg);
        if (!lo.bulk_page_label.isEmpty()) {
            var pbuf: [20]u8 = undefined;
            const plbl = std.fmt.bufPrint(&pbuf, "p. {d}/{d}", .{ cur_page + 1, total_pages }) catch "p. 1/1";
            txt(ctx, lo.bulk_page_label, .caption, plbl, .center, th.ink, th.bg);
        }
        return;
    }

    // Normal mode: clickable breadcrumb segments + Refresh + Up + Select
    if (!lo.breadcrumb_path.isEmpty()) {
        const role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
        const fid = ctx.font(role);
        var segs: [files_layout.max_breadcrumb_segs]files_layout.BreadcrumbSegment = undefined;
        const seg_n = files_layout.computeBreadcrumbSegments(app.currentPath(), lo.breadcrumb_path, fid, &segs);
        for (segs[0..seg_n], 0..) |seg, idx| {
            if (idx > 0) {
                const prev_r = segs[idx - 1].rect.right();
                if (seg.rect.x > prev_r) {
                    txt(ctx, Rect.init(prev_r, lo.breadcrumb_path.y, seg.rect.x - prev_r, lo.breadcrumb_path.h), role, "/", .center, th.muted, th.bg);
                }
            }
            const is_last = (idx + 1 == seg_n);
            const raw_lbl = seg.label(app.currentPath());
            var el_buf: [files_app.max_name_len + 4]u8 = undefined;
            const shown = formatEllipsis(fid, raw_lbl, seg.rect.w -| 8, &el_buf);
            if (!seg.is_ellipsis and !is_last) {
                const rad = @min(@as(u16, 8), seg.rect.h / 2);
                ui_gfx.fillRoundedRect(ctx.surf, seg.rect, rad, th.surface);
                ui_gfx.strokeRoundedRect(ctx.surf, seg.rect, rad, 1, th.border_strong);
                txt(ctx, seg.rect.insetXY(4, 0), role, shown, .center, th.ink, th.surface);
            } else {
                txt(ctx, seg.rect, role, shown, .left, if (seg.is_ellipsis) th.muted else th.ink, th.bg);
            }
        }
    }

    if (!lo.breadcrumb_refresh_pill.isEmpty()) {
        const r_lbl = if (lo.compact) "Ref" else "Refresh";
        drawPillBtn(ctx, lo.breadcrumb_refresh_pill, .caption, r_lbl, false, true, th.bg);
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

fn drawFilterOrSearchBar(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    if (lo.filter_bar.isEmpty()) return;
    ctx.surf.fillRect(lo.filter_bar, th.bg);
    ui_gfx.drawRule(ctx.surf, 0, lo.filter_bar.bottom() -| 1, lo.filter_bar.w, th.border, false);

    if (app.isSearchBarVisible()) {
        if (!lo.search_input_pill.isEmpty()) {
            const r = lo.search_input_pill;
            const rad = @min(th.radius_pill, r.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.surface);
            ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
            var sbuf: [files_app.max_name_len + 32]u8 = undefined;
            const q = app.searchQuery();
            const raw = if (q.len == 0)
                "Tap to type search..."
            else
                std.fmt.bufPrint(&sbuf, "Search: {s} ({d})", .{ q, app.visibleCount() }) catch q;
            var ebuf: [files_app.max_name_len + 36]u8 = undefined;
            const shown = formatEllipsis(ctx.font(.caption), raw, r.w -| 20, &ebuf);
            txt(ctx, r.insetXY(12, 0), .caption, shown, .left, if (q.len == 0) th.muted else th.ink, th.surface);
        }
        const scp_lbl = if (app.search_recursive) "All SD" else "Folder";
        drawPillBtn(ctx, lo.search_scope_pill, .caption, scp_lbl, app.search_recursive, true, th.bg);
        drawPillBtn(ctx, lo.search_clear_pill, .caption, "Clear", false, true, th.bg);
        return;
    }

    for (features.TypeFilter.all_filters, 0..) |tf, idx| {
        const chip = lo.filter_chips[idx];
        if (chip.isEmpty()) continue;
        drawPillBtn(ctx, chip, .caption, tf.label(), app.type_filter == tf, true, th.surface);
    }
}

fn drawClipboardBar(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const bar = lo.clipboard_bar;
    ctx.surf.fillRect(bar, th.surface_alt);
    ui_gfx.drawRule(ctx.surf, 0, bar.bottom() -| 1, bar.w, th.border_strong, false);

    if (!lo.clipboard_label.isEmpty()) {
        var buf: [files_app.max_path_len + 48]u8 = undefined;
        const verb = if (app.clipboard.op == .cut) "Cut" else "Copy";
        const raw = if (app.clipboard.count == 1)
            std.fmt.bufPrint(&buf, "{s}: {s} ({s})", .{ verb, app.clipboard.items[0].name(), app.clipboard.srcDir() }) catch verb
        else
            std.fmt.bufPrint(&buf, "{s} {d} items ({s})", .{ verb, app.clipboard.count, app.clipboard.srcDir() }) catch verb;
        var el_buf: [files_app.max_path_len + 52]u8 = undefined;
        const shown = formatEllipsis(ctx.font(.caption), raw, lo.clipboard_label.w, &el_buf);
        txt(ctx, lo.clipboard_label, .caption, shown, .left, th.ink, th.surface_alt);
    }
    const pst_lbl = if (lo.compact) "Paste" else "Paste Here";
    drawPillBtn(ctx, lo.clipboard_paste_btn, .caption, pst_lbl, true, app.sd_mounted, th.bg);
    drawPillBtn(ctx, lo.clipboard_clear_btn, .caption, "Clear", false, true, th.bg);
}

fn drawFileList(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) usize {
    const th = ctx.theme;
    const per_page = @max(lo.visible_row_count, 1);
    const start_idx = app.pageStartIndex(per_page);
    const vis_total = app.visibleCount();
    const is_rec = app.isRecursiveSearchActive();
    var drawn: usize = 0;

    for (lo.rows[0..lo.visible_row_count], 0..) |row, i| {
        const vis_idx = start_idx + i;
        if (vis_idx >= vis_total) break;
        const entry = app.visibleEntry(vis_idx) orelse break;
        const raw_idx = app.visibleToRawIndex(vis_idx);
        const bulk_checked = app.bulk_mode and raw_idx != null and app.isIndexSelected(raw_idx.?);
        const modal_selected = (!app.bulk_mode and app.modal != .none and raw_idx != null and raw_idx.? == app.selected_entry_idx);
        const selected = bulk_checked or modal_selected;
        const card_bg = if (selected) th.surface_alt else th.surface;
        const card_border = if (selected) th.border_strong else th.border;

        ui_gfx.drawCardElevated(ctx.surf, row.card, th.radius_card, card_bg, card_border, if (selected) 2 else 1);
        if (selected) {
            ui_gfx.strokeRoundedRect(ctx.surf, row.card, th.radius_card, 2, th.border_strong);
        }

        const dir_hint: ?[]const u8 = if (is_rec) app.visibleEntryDir(vis_idx) else null;
        if (app.bulk_mode) {
            if (bulk_checked and row.card.h > 20) {
                const bar_w: u16 = if (lo.compact) 4 else 6;
                const bar_r = Rect.init(row.card.x +| 4, row.card.y +| 10, bar_w, row.card.h -| 20);
                ui_gfx.fillRoundedRect(ctx.surf, bar_r, bar_w / 2, th.accent);
            }
            drawCheckbox(ctx, row.checkbox_rect, bulk_checked);
            drawEntryIcon(ctx, entry.kind, row.bulk_icon_rect, th.ink, card_bg);
            drawRowTexts(ctx, lo.compact, entry, dir_hint, row.bulk_name_rect, row.bulk_meta_rect, row.bulk_size_rect, card_bg);
        } else {
            drawEntryIcon(ctx, entry.kind, row.icon_rect, th.ink, card_bg);
            drawRowTexts(ctx, lo.compact, entry, dir_hint, row.name_rect, row.meta_rect, row.size_rect, card_bg);
            if (!row.action_btn.isEmpty()) {
                drawDotsActionBtn(ctx, row.action_btn);
            }
        }
        drawn += 1;
    }
    return drawn;
}

fn drawRowTexts(
    ctx: RenderCtx,
    compact: bool,
    entry: *const files_app.FileEntry,
    dir_hint: ?[]const u8,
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
        var meta_buf: [96]u8 = undefined;
        var mw = ui_gfx.fmt.SliceWriter.init(&meta_buf);
        if (dir_hint) |dh| {
            mw.writeSlice(dh);
            mw.writeSlice(" - ");
        }
        if (entry.is_dir) {
            mw.writeSlice("Folder");
            if (entry.item_count) |cnt| {
                mw.writeSlice(" - ");
                if (cnt == 0) {
                    mw.writeSlice("empty");
                } else if (cnt == 1) {
                    mw.writeSlice("1 item");
                } else {
                    mw.writeUint(cnt);
                    mw.writeSlice(" items");
                }
            }
        } else {
            mw.writeSlice(entry.kind.label());
            if (size_rect.isEmpty()) {
                mw.writeSlice(" - ");
                mw.writeSlice(sz_str);
            }
        }
        var dt_buf: [16]u8 = undefined;
        const dt_str = files_app.formatModDate(&dt_buf, entry.mod_date);
        if (dt_str.len > 0) {
            mw.writeSlice(" - ");
            mw.writeSlice(dt_str);
        }
        var el_buf: [100]u8 = undefined;
        const meta_shown = formatEllipsis(ctx.font(.caption), mw.written(), meta_rect.w, &el_buf);
        txt(ctx, meta_rect, .caption, meta_shown, .left, th.muted, card_bg);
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
    } else if (app.isViewFiltered()) {
        drawEntryIcon(ctx, .other, icon_r, th.ink, th.surface);
        txt(ctx, Rect.init(ec.x +| 16, icon_r.bottom() +| 16, ec.w -| 32, 40), .heading, "No matching items", .center, th.ink, th.surface);
        const sub = if (app.search_recursive) "No matches found across SD card" else "Try clearing search or type filter";
        txt(ctx, Rect.init(ec.x +| 16, icon_r.bottom() +| 62, ec.w -| 32, 30), .caption, sub, .center, th.muted, th.surface);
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
    const vis_count = app.visibleCount();
    const total_pages = files_app.FilesApp.pageCountFor(vis_count, per_page);
    const cur_page = @min(app.page_index, total_pages - 1);

    drawPillBtn(ctx, lo.footer_prev_pill, .caption, "< Prev", false, app.sd_mounted and cur_page > 0, th.bg);
    drawPillBtn(ctx, lo.footer_next_pill, .caption, "Next >", false, app.sd_mounted and cur_page + 1 < total_pages, th.bg);

    if (!lo.footer_page_label.isEmpty()) {
        var top_buf: [56]u8 = undefined;
        const top_lbl = if (!app.sd_mounted)
            "No SD card"
        else if (vis_count == 1)
            std.fmt.bufPrint(&top_buf, "Page {d}/{d} - 1 item", .{ cur_page + 1, total_pages }) catch "Page 1/1"
        else
            std.fmt.bufPrint(&top_buf, "Page {d}/{d} - {d} items", .{ cur_page + 1, total_pages, vis_count }) catch "Page 1/1";

        if (app.sd_mounted and app.storage_valid and lo.footer_page_label.h >= 48) {
            const top_r = Rect.init(lo.footer_page_label.x, lo.footer_page_label.y +| 4, lo.footer_page_label.w, lo.footer_page_label.h / 2 -| 4);
            const bot_r = Rect.init(lo.footer_page_label.x, top_r.bottom(), lo.footer_page_label.w, lo.footer_page_label.h / 2 -| 8);
            txt(ctx, top_r, .caption, top_lbl, .center, th.ink, th.surface);

            var sp_buf: [48]u8 = undefined;
            const sp_lbl = files_app.formatStorageSpace(&sp_buf, app.storage_free_bytes, app.storage_total_bytes);
            txt(ctx, bot_r, .caption, sp_lbl, .center, th.muted, th.surface);

            const bar_w = @min(@as(u16, 220), lo.footer_page_label.w -| 24);
            if (bar_w >= 48) {
                const used = app.storage_total_bytes -| app.storage_free_bytes;
                const fill_permille: u16 = if (app.storage_total_bytes > 0)
                    @intCast(@min(@as(u64, 1000), (used *| 1000) / app.storage_total_bytes))
                else
                    0;
                const bar_r = Rect.init(
                    lo.footer_page_label.x +| (lo.footer_page_label.w -| bar_w) / 2,
                    lo.footer_page_label.bottom() -| 9,
                    bar_w,
                    6,
                );
                ui_gfx.drawProgressBar(ctx.surf, bar_r, fill_permille, th.accent, th.track, th.border, false);
            }
        } else {
            txt(ctx, lo.footer_page_label, .caption, top_lbl, .center, th.ink, th.surface);
        }
    }
}

fn drawBulkActionBar(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const sel_n = app.selectedCount();
    const opt_n = app.selectedOptimizableCount();
    const all_selected = app.entry_count > 0 and sel_n == app.entry_count;

    drawPillBtn(ctx, lo.bulk_all_btn, .caption, if (all_selected) "None" else "All", false, app.entry_count > 0, th.bg);

    var cp_buf: [20]u8 = undefined;
    const cp_lbl = if (lo.compact) "Copy" else (std.fmt.bufPrint(&cp_buf, "Copy ({d})", .{sel_n}) catch "Copy");
    drawPillBtn(ctx, lo.bulk_copy_btn, .caption, cp_lbl, false, sel_n > 0, th.bg);

    var ct_buf: [20]u8 = undefined;
    const ct_lbl = if (lo.compact) "Cut" else (std.fmt.bufPrint(&ct_buf, "Cut ({d})", .{sel_n}) catch "Cut");
    drawPillBtn(ctx, lo.bulk_cut_btn, .caption, ct_lbl, false, sel_n > 0, th.bg);

    var mv_buf: [20]u8 = undefined;
    const mv_lbl = if (lo.compact) "Move" else (std.fmt.bufPrint(&mv_buf, "Move ({d})", .{sel_n}) catch "Move");
    drawPillBtn(ctx, lo.bulk_move_btn, .caption, mv_lbl, false, sel_n > 0, th.bg);

    var opt_buf: [24]u8 = undefined;
    const opt_lbl = if (lo.compact) "Opt" else (std.fmt.bufPrint(&opt_buf, "Opt ({d})", .{opt_n}) catch "Opt");
    drawPillBtn(ctx, lo.bulk_opt_btn, .caption, opt_lbl, false, opt_n > 0, th.bg);

    var del_buf: [24]u8 = undefined;
    const del_lbl = if (lo.compact) "Del" else (std.fmt.bufPrint(&del_buf, "Del ({d})", .{sel_n}) catch "Del");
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
        const d: u16 = ((2026 - 1980) << 9) | (4 << 5) | 12;
        const t: u16 = (14 << 11) | (30 << 5);
        if (std.mem.eql(u8, dir_path, "/BOOKS")) {
            if (self.empty_books) return 0;
            out[0] = files_app.FileEntry.initWithMeta("Dune_Frank_Herbert_Special_Collector_Edition.EPUB", 145_408, false, null, d, t);
            out[1] = files_app.FileEntry.initWithMeta("Notes.TXT", 2_048, false, null, d, t);
            return 2;
        }
        out[0] = files_app.FileEntry.initWithMeta("BOOKS", 0, true, 2, d, t);
        out[1] = files_app.FileEntry.initWithMeta("MUSIC", 0, true, 0, d, t);
        out[2] = files_app.FileEntry.initWithMeta("EXTRA_SUBDIR", 0, true, 5, d, t);
        out[3] = files_app.FileEntry.initWithMeta("Very_Long_Editorial_Anthology_Title_Volume_One.EPUB", 145_408, false, null, d, t);
        out[4] = files_app.FileEntry.initWithMeta("KindOfBlue_96kHz.FLAC", 48_120_000, false, null, d, t);
        out[5] = files_app.FileEntry.initWithMeta("IMG_0042.PGM", 524_288, false, null, d, t);
        out[6] = files_app.FileEntry.initWithMeta("Chess.FWAPP", 65_536, false, null, d, t);
        out[7] = files_app.FileEntry.init("README.MD", 3_200, false);
        out[8] = files_app.FileEntry.init("Archive_01.TXT", 10_240, false);
        out[9] = files_app.FileEntry.init("Archive_02.TXT", 10_240, false);
        out[10] = files_app.FileEntry.init("Archive_03.TXT", 10_240, false);
        out[11] = files_app.FileEntry.init("Archive_04.TXT", 10_240, false);
        return 12;
    }

    fn space(_: ?*anyopaque) files_app.FileError!files_app.StorageSpace {
        return .{ .free_bytes = 18 * 1024 * 1024 * 1024, .total_bytes = 64 * 1024 * 1024 * 1024 };
    }
};

test "files renderer epaper_light contrast tests across root, subfolder, search, clipboard, modals, empty SD, and errors" {
    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 1072, .h = 1408 },
        .{ .w = 480, .h = 800 },
    };

    var fs = RenderFixtureFs{};
    var app = files_app.FilesApp.init();
    app.attachFileOps(.{ .ctx = &fs, .list_dir = RenderFixtureFs.listDir, .storage_space = RenderFixtureFs.space });

    for (viewports) |vp| {
        const fb_len = Surface.bytesPerRow(vp.w, .gray4) * vp.h;
        const fb = try std.testing.allocator.alloc(u8, fb_len);
        defer std.testing.allocator.free(fb);

        const th: *const Theme = &Theme.epaper_light;
        var surf = Surface.init(vp.w, vp.h, fb, .gray4);
        const ctx = RenderCtx{ .surf = &surf, .theme = th };
        const lo = Layout.compute(vp.w, vp.h, th);

        // 1. Root directory populated (multi-page + SD storage space meter + folder counts + timestamps)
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
        try std.testing.expect(measureRectContrast(&surf, lo.filter_bar).span() >= 10);
        const bg_px = surf.getPixel(lo.list_area.x + 2, lo.list_area.y + 2).toGray4();
        try std.testing.expect(bg_px >= 13);
        const crc_root = surf.crc32();

        // 2. Subfolder (/BOOKS) with clickable breadcrumbs
        app.handleAction(.{ .quick_jump = .books });
        const st_sub = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(@as(usize, 2), st_sub.rows_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.breadcrumb_bar).span() >= 10);
        try std.testing.expect(surf.crc32() != crc_root);

        // 3. Action Sheet modal + Info modal (5 rows including Modified)
        app.handleAction(.{ .open_action_sheet = 0 });
        const st_sheet = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.action_sheet, st_sheet.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.sheet_opt_card).span() >= 12);
        const crc_sheet = surf.crc32();

        app.handleAction(.action_sheet_info);
        const st_info = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.info_sheet, st_info.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.info_card).span() >= 12);
        try std.testing.expect(surf.crc32() != crc_sheet);
        app.handleAction(.info_close);

        // 4. VirtualKeyboard Rename modal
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

        // 6. Delete confirmation modal (folder with recursive toggle)
        app.handleAction(.{ .open_action_sheet = 0 }); // BOOKS dir
        app.handleAction(.action_sheet_delete);
        const st_del = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.delete_confirm, st_del.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.delete_card).span() >= 12);
        try std.testing.expect(measureRectContrast(&surf, lo.delete_recursive_btn).span() >= 10);
        try std.testing.expect(surf.crc32() != crc_move);
        app.handleAction(.delete_cancel);

        // 6b. Bulk mode rows + compact breadcrumb pager + Bulk Action Bar + Optimize modal with Keep Original
        app.enterBulkMode();
        app.toggleSelectIndex(0);
        app.toggleSelectIndex(app.entry_count - 1);
        const st_bulk = Renderer.draw(&app, ctx);
        try std.testing.expect(st_bulk.rows_drawn >= 5);
        try std.testing.expect(measureRectContrast(&surf, lo.bulk_page_label).span() >= 10);
        try std.testing.expect(measureRectContrast(&surf, lo.footer_bar).span() >= 12);
        const crc_bulk = surf.crc32();

        app.startBulkOptimize();
        const st_opt = Renderer.draw(&app, ctx);
        try std.testing.expectEqual(files_app.ModalState.optimize_confirm, st_opt.modal_drawn);
        try std.testing.expect(measureRectContrast(&surf, lo.opt_card).span() >= 12);
        try std.testing.expect(measureRectContrast(&surf, lo.opt_keep_orig_btn).span() >= 10);
        try std.testing.expect(surf.crc32() != crc_bulk);
        app.handleAction(.optimize_cancel);

        // 6c. Clipboard Copy banner persists across navigation
        app.handleAction(.bulk_copy);
        app.handleAction(.{ .quick_jump = .books });
        const st_clip = Renderer.draw(&app, ctx);
        try std.testing.expect(st_clip.clipboard_drawn);
        const lo_clip = Layout.computeForApp(vp.w, vp.h, th, true);
        try std.testing.expect(measureRectContrast(&surf, lo_clip.clipboard_bar).span() >= 12);
        app.handleAction(.clipboard_clear);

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
