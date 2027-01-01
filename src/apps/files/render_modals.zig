//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Modal dialog renderers for the editorial E-Ink File Explorer (`files`),
//! split from `src/apps/files/render.zig` to keep both render modules concise.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const files_app = @import("app.zig");
const files_layout = @import("layout.zig");
const files_render = @import("render.zig");

const Color = ui_gfx.Color;
const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;
const Layout = files_layout.Layout;

fn txt(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, s: []const u8, al: ui_gfx.TextAlign, fg: Color, bg: Color) void {
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(role), r, s, al, fg, bg);
}

fn drawModalFrame(ctx: RenderCtx, card: Rect) void {
    const th = ctx.theme;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    ui_gfx.fillRectScrim(ctx.surf, Rect.init(0, 0, w, h));
    ui_gfx.drawCardElevated(ctx.surf, card, th.radius_card, th.bg, th.border_strong, 3);
    ui_gfx.strokeRoundedRect(ctx.surf, card, th.radius_card, 3, th.border_strong);
}

fn drawToggleCheckboxRow(ctx: RenderCtx, r: Rect, label: []const u8, checked: bool) void {
    if (r.isEmpty() or r.w < 48 or r.h < 24) return;
    const th = ctx.theme;
    const rad = @min(th.radius_card, r.h / 3);
    const bg = if (checked) th.surface_alt else th.surface;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, bg);
    ui_gfx.strokeRoundedRect(ctx.surf, r, rad, if (checked) 2 else 1, th.border_strong);

    const cb_sz: u16 = @min(@as(u16, 24), r.h -| 12);
    const cb_r = Rect.init(r.x +| 12, r.y +| (r.h -| cb_sz) / 2, cb_sz, cb_sz);
    files_render.drawCheckbox(ctx, cb_r, checked);

    const lbl_x = cb_r.right() +| 12;
    if (r.right() > lbl_x + 16) {
        txt(ctx, Rect.init(lbl_x, r.y, r.right() -| lbl_x -| 8, r.h), .caption, label, .left, th.ink, bg);
    }
}

pub fn drawActionSheet(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    const is_opt = app.isSelectedEntryOptimizable();
    const card = if (is_opt) lo.sheet_opt_card else lo.sheet_card;
    const title_r = if (is_opt) lo.sheet_opt_title else lo.sheet_title;
    const sub_r = if (is_opt) lo.sheet_opt_subtitle else lo.sheet_subtitle;
    const div_y = if (is_opt) lo.sheet_opt_divider_y else lo.sheet_divider_y;
    const copy_r = if (is_opt) lo.sheet_opt_copy_btn else lo.sheet_copy_btn;
    const cut_r = if (is_opt) lo.sheet_opt_cut_btn else lo.sheet_cut_btn;
    if (card.isEmpty()) return;
    const th = ctx.theme;
    drawModalFrame(ctx, card);

    const entry = app.selectedEntry();
    const is_dir = if (entry) |e| e.is_dir else false;

    if (!title_r.isEmpty()) {
        var nbuf: [files_app.max_name_len + 4]u8 = undefined;
        const title = if (entry) |e|
            files_render.formatEllipsis(ctx.font(.body), e.name(), title_r.w, &nbuf)
        else
            "Item Actions";
        txt(ctx, title_r, .body, title, .center, th.ink, th.bg);
    }
    if (!sub_r.isEmpty()) {
        var sz_buf: [36]u8 = undefined;
        const sub = if (entry) |e| blk: {
            if (e.is_dir) {
                if (e.item_count) |cnt| {
                    break :blk if (cnt == 0)
                        "Folder - empty"
                    else if (cnt == 1)
                        "Folder - 1 item"
                    else
                        std.fmt.bufPrint(&sz_buf, "Folder - {d} items", .{cnt}) catch "Folder";
                }
                break :blk "Folder";
            }
            break :blk files_app.formatSize(&sz_buf, e.size_bytes, false);
        } else "";
        txt(ctx, sub_r, .caption, sub, .center, th.muted, th.bg);
    }

    if (div_y > card.y and div_y < card.bottom()) {
        const pad_x: u16 = if (lo.compact) 18 else 28;
        ui_gfx.drawRule(ctx.surf, card.x +| pad_x, div_y, card.w -| (pad_x *| 2), th.border, false);
    }

    // Copy & Cut split row
    if (!copy_r.isEmpty()) {
        const rad = @min(th.radius_pill, copy_r.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, copy_r, rad, th.surface);
        ui_gfx.strokeRoundedRect(ctx.surf, copy_r, rad, 1, th.border_strong);
        txt(ctx, copy_r.insetXY(6, 0), .body, "Copy", .center, th.ink, th.surface);
    }
    if (!cut_r.isEmpty()) {
        const rad = @min(th.radius_pill, cut_r.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, cut_r, rad, th.surface);
        ui_gfx.strokeRoundedRect(ctx.surf, cut_r, rad, 1, th.border_strong);
        txt(ctx, cut_r.insetXY(6, 0), .body, "Cut", .center, th.ink, th.surface);
    }

    const opt_lbl = if (lo.compact) "Convert (.RBOOK)" else "Convert to Grayscale (.RBOOK)";
    const labels = [7][]const u8{
        if (is_dir) "Open Folder" else "Open",
        "Rename",
        "Move",
        "Delete",
        "Info",
        "Cancel",
        opt_lbl,
    };
    const btn_count: usize = if (is_opt) 7 else 6;
    for (0..btn_count) |i| {
        const btn = if (is_opt) lo.sheet_opt_btns[i] else lo.sheet_btns[i];
        if (btn.isEmpty()) continue;
        if (i == 0) {
            files_render.drawPillBtn(ctx, btn, .body, labels[i], true, true, th.bg);
        } else if (i == 6) {
            // Visually separated below divider alongside Delete (RA8FW-2601)
            const rad = @min(th.radius_pill, btn.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, btn, rad, th.bg);
            ui_gfx.strokeRoundedRect(ctx.surf, btn, rad, 2, th.border_strong);
            txt(ctx, btn.insetXY(8, 0), .caption, labels[i], .center, th.ink, th.bg);
        } else if (i == 3) {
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

pub fn drawInfoModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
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
        var dt_raw: [24]u8 = undefined;
        var dt_buf: [48]u8 = undefined;

        const full_path = files_app.joinPath(app.currentPath(), e.name(), &path_raw);
        const type_line = if (e.kind.targetAppId()) |aid|
            std.fmt.bufPrint(&type_buf, "Type: {s} ({s})", .{ e.kind.label(), aid }) catch e.kind.label()
        else
            std.fmt.bufPrint(&type_buf, "Type: {s}", .{e.kind.label()}) catch e.kind.label();

        const sz_str = files_app.formatSize(&sz_raw, e.size_bytes, e.is_dir);
        const size_line = if (e.is_dir) blk: {
            if (e.item_count) |cnt| {
                break :blk if (cnt == 0)
                    "Contents: Empty folder"
                else if (cnt == 1)
                    "Contents: 1 item"
                else
                    std.fmt.bufPrint(&sz_buf, "Contents: {d} items", .{cnt}) catch "Contents: Directory";
            }
            break :blk "Contents: Directory";
        } else std.fmt.bufPrint(&sz_buf, "Size: {s} ({d} B)", .{ sz_str, e.size_bytes }) catch sz_str;

        const dt_str = files_app.formatModDateTime(&dt_raw, e.mod_date, e.mod_time);
        const mod_line = if (dt_str.len > 0)
            std.fmt.bufPrint(&dt_buf, "Modified: {s}", .{dt_str}) catch "Modified: --"
        else
            "Modified: --";

        const rows = [5][]const u8{
            files_render.formatEllipsis(ctx.font(.caption), e.name(), lo.info_rows[0].w, &name_buf),
            files_render.formatEllipsis(ctx.font(.caption), full_path, lo.info_rows[1].w, &path_buf),
            type_line,
            size_line,
            mod_line,
        };
        for (lo.info_rows, 0..) |rr, i| {
            if (rr.isEmpty()) continue;
            txt(ctx, rr, .caption, rows[i], .left, if (i == 0) th.ink else th.muted, th.bg);
        }
    }

    files_render.drawPillBtn(ctx, lo.info_close_btn, .body, "Close", true, true, th.bg);
}

pub fn drawTextInputModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    if (lo.input_card.isEmpty()) return;
    const th = ctx.theme;
    // Dim only the backdrop above the bottom-docked VirtualKeyboard (for search, keeps live results visible!)
    if (lo.input_card.y > 0) {
        ui_gfx.fillRectScrim(ctx.surf, Rect.init(0, 0, ctx.surf.width(), lo.input_card.y));
    }

    const banner_h = lo.kb_bounds.y -| lo.input_card.y;
    const banner_r = Rect.init(lo.input_card.x, lo.input_card.y, lo.input_card.w, banner_h);
    ctx.surf.fillRect(banner_r, th.surface);
    ui_gfx.drawRule(ctx.surf, banner_r.x, banner_r.y, banner_r.w, th.border_strong, false);

    const title = switch (app.input_purpose) {
        .new_folder => "NEW FOLDER",
        .rename_entry => "RENAME ITEM",
        .search => "SEARCH FILES",
    };
    if (!lo.input_title.isEmpty()) {
        txt(ctx, lo.input_title, .body, title, .left, th.ink, th.surface);
    }
    if (app.input_purpose == .search and !lo.input_search_scope_btn.isEmpty()) {
        const scp_lbl = if (app.search_recursive) "All SD" else "Folder";
        files_render.drawPillBtn(ctx, lo.input_search_scope_btn, .caption, scp_lbl, app.search_recursive, true, th.bg);
    }

    app.kb.draw(ctx, lo.kb_bounds);
}

pub fn drawMoveModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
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
        const shown = files_render.formatEllipsis(ctx.font(.caption), sub, lo.move_subtitle.w, &sbuf);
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
        const path_lbl = files_render.formatEllipsis(ctx.font(.caption), app.move_targets[idx].path(), rr.w -| 48, &pbuf);
        txt(ctx, rr.insetXY(14, 0), .caption, path_lbl, .left, row_fg, row_bg);
        if (sel and rr.w >= 48) {
            ui_gfx.drawIcon(ctx.surf, .check, rr.right() -| 30, rr.y +| (rr.h -| 18) / 2, 18, row_fg, row_bg);
        }
    }

    if (total_pages > 1) {
        files_render.drawPillBtn(ctx, lo.move_prev_btn, .caption, "Prev", false, page > 0, th.bg);
        files_render.drawPillBtn(ctx, lo.move_next_btn, .caption, "Next", false, page + 1 < total_pages, th.bg);
        var pbuf: [24]u8 = undefined;
        const plbl = std.fmt.bufPrint(&pbuf, "{d}/{d}", .{ page + 1, total_pages }) catch "1/1";
        txt(ctx, lo.move_page_label, .caption, plbl, .center, th.muted, th.bg);
    }

    files_render.drawPillBtn(ctx, lo.move_cancel_btn, .caption, "Cancel", false, true, th.bg);
    files_render.drawPillBtn(ctx, lo.move_confirm_btn, .caption, "Move Here", true, app.move_target_count > 0, th.bg);
}

pub fn drawDeleteModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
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
            const shown = files_render.formatEllipsis(ctx.font(.body), raw, lo.delete_target_rect.w, &ebuf);
            txt(ctx, lo.delete_target_rect, .body, shown, .center, th.ink, th.bg);
        }
        if (!lo.delete_warn_rect.isEmpty()) {
            txt(ctx, lo.delete_warn_rect, .caption, "This cannot be undone.", .center, th.muted, th.bg);
        }
        if (app.hasSelectedDirForDelete()) {
            drawToggleCheckboxRow(ctx, lo.delete_recursive_btn, "Delete non-empty folders recursively", app.delete_recursive);
        }
        files_render.drawPillBtn(ctx, lo.delete_cancel_btn, .body, "Cancel", false, true, th.bg);
        files_render.drawPillBtn(ctx, lo.delete_confirm_btn, .body, "Delete All", true, true, th.bg);
        return;
    }

    const entry = app.selectedEntry();
    const is_dir = if (entry) |e| e.is_dir else false;
    txt(ctx, lo.delete_title, .heading, if (is_dir) "DELETE FOLDER?" else "DELETE FILE?", .center, th.ink, th.bg);

    if (!lo.delete_target_rect.isEmpty()) {
        var nbuf: [files_app.max_name_len + 4]u8 = undefined;
        const name = if (entry) |e|
            files_render.formatEllipsis(ctx.font(.body), e.name(), lo.delete_target_rect.w, &nbuf)
        else
            "";
        txt(ctx, lo.delete_target_rect, .body, name, .center, th.ink, th.bg);
    }
    if (!lo.delete_warn_rect.isEmpty()) {
        txt(ctx, lo.delete_warn_rect, .caption, "This cannot be undone.", .center, th.muted, th.bg);
    }
    if (is_dir) {
        drawToggleCheckboxRow(ctx, lo.delete_recursive_btn, "Delete folder contents recursively", app.delete_recursive);
    }

    files_render.drawPillBtn(ctx, lo.delete_cancel_btn, .body, "Cancel", false, true, th.bg);
    files_render.drawPillBtn(ctx, lo.delete_confirm_btn, .body, if (is_dir and app.delete_recursive) "Delete Tree" else "Delete", true, true, th.bg);
}

pub fn drawOptimizeModal(app: *const files_app.FilesApp, ctx: RenderCtx, lo: *const Layout) void {
    if (lo.opt_card.isEmpty()) return;
    const th = ctx.theme;
    drawModalFrame(ctx, lo.opt_card);

    const title_role: ui_gfx.FontRole = if (lo.compact) .body else .heading;
    var tbuf: [40]u8 = undefined;
    const title = if (app.optimize_bulk_pending) blk: {
        const n = app.selectedOptimizableCount();
        break :blk if (n == 1)
            "Convert 1 Book (.RBOOK)?"
        else
            std.fmt.bufPrint(&tbuf, "Convert {d} Books (.RBOOK)?", .{n}) catch "Convert Books?";
    } else "Convert to .RBOOK?";
    txt(ctx, lo.opt_title, title_role, title, .center, th.ink, th.bg);

    if (!lo.opt_target_rect.isEmpty()) {
        const target_role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
        var sbuf: [files_app.max_name_len + 32]u8 = undefined;
        const raw = if (app.optimize_bulk_pending) blk: {
            const n = app.selectedOptimizableCount();
            break :blk std.fmt.bufPrint(&sbuf, "{d} EPUB/CBZ file(s) selected", .{n}) catch "EPUB/CBZ selected";
        } else if (app.selectedEntry()) |e| e.name() else "";
        var ebuf: [files_app.max_name_len + 36]u8 = undefined;
        const shown = files_render.formatEllipsis(ctx.font(target_role), raw, lo.opt_target_rect.w, &ebuf);
        txt(ctx, lo.opt_target_rect, target_role, shown, .center, th.ink_soft, th.bg);
    }

    if (!lo.opt_warn_rect.isEmpty()) {
        ui_gfx.fillRoundedRect(ctx.surf, lo.opt_warn_rect, 10, th.surface);
        ui_gfx.strokeRoundedRect(ctx.surf, lo.opt_warn_rect, 10, 2, th.border_strong);
        const warn_msg = if (app.optimize_keep_original)
            "Non-destructive: Saves a 4-bit grayscale .RBOOK (1072x1448) copy alongside the original file(s). Originals stay untouched."
        else
            "Destructive: Converts to 4-bit grayscale .RBOOK (1072x1448) and replaces the original file(s). Original color and resolution cannot be recovered.";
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
        const safe_msg = "Safe atomic write: originals stay intact if space runs out or verification fails.";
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

    drawToggleCheckboxRow(ctx, lo.opt_keep_orig_btn, "Keep Original file (save .RBOOK copy)", app.optimize_keep_original);

    const btn_role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
    files_render.drawPillBtn(ctx, lo.opt_cancel_btn, btn_role, "Cancel", false, true, th.bg);
    files_render.drawPillBtn(
        ctx,
        lo.opt_confirm_btn,
        btn_role,
        if (app.optimize_keep_original) "Convert & Keep" else "Optimize & Replace",
        true,
        true,
        th.bg,
    );
}
